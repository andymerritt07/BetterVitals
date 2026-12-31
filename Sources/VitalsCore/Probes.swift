import Foundation

public struct ProbeResult: Sendable, Equatable {
    public var address: String
    public var milliseconds: Double?
    public var failure: String?
}

/// Unprivileged in-process probes. ICMP uses datagram ICMP sockets, which macOS allows without root.
public enum Prober {
    private static let queue = DispatchQueue(label: "vitals.probe", qos: .userInitiated, attributes: .concurrent)

    /// Runs blocking work off the cooperative pool.
    public static func offload<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { c in queue.async { c.resume(returning: body()) } }
    }

    public static func probe(host: String, method: ProbeTarget.Method, port: Int, timeout: Double = 1.5) async -> ProbeResult {
        await offload {
            guard let addr = SockAddr.resolve(host, port: method == .tcp ? port : 0) else {
                return ProbeResult(address: host, milliseconds: nil, failure: "Name resolution failed")
            }
            return method == .icmp ? icmp(addr, timeout: timeout) : tcp(addr, timeout: timeout)
        }
    }

    static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }

    static func icmp(_ addr: SockAddr, timeout: Double) -> ProbeResult {
        let v6 = addr.family == AF_INET6
        func fail(_ m: String) -> ProbeResult { .init(address: addr.text, milliseconds: nil, failure: m) }
        let fd = socket(addr.family, SOCK_DGRAM, v6 ? Int32(IPPROTO_ICMPV6) : Int32(IPPROTO_ICMP))
        guard fd >= 0 else { return fail(errnoText()) }
        defer { close(fd) }
        enableTimestamps(fd)

        let token = (0..<48).map { _ in UInt8.random(in: 0...255) }
        let ids = (0..<4).map { _ in UInt8.random(in: 0...255) }
        var pkt: [UInt8] = [v6 ? 128 : 8, 0, 0, 0] + ids + token
        if !v6 {   // the kernel fills in the ICMPv6 checksum
            let c = checksum(pkt)
            pkt[2] = UInt8(c >> 8); pkt[3] = UInt8(c & 255)
        }
        let start = now()
        let sent = addr.withPointer { sa, len in sendto(fd, pkt, pkt.count, 0, sa, len) }
        guard sent == pkt.count else { return fail(errnoText()) }

        var buf = [UInt8](repeating: 0, count: 2048)
        while true {
            let left = timeout * 1000 - (now() - start)
            guard left > 0 else { return fail("No reply within \(Int(timeout * 1000)) ms") }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, Int32(left.rounded(.up))) > 0 else { continue }
            let (n, end) = receive(fd, &buf)
            guard n > 0 else { return fail(errnoText()) }
            // Replies to other processes can arrive here too, so match on the random payload.
            let off = !v6 && buf[0] >> 4 == 4 ? Int(buf[0] & 0x0f) * 4 : 0
            guard n >= off + 8 + token.count, buf[off] == (v6 ? 129 : 0),
                  buf[(off + 8)..<(off + 8 + token.count)].elementsEqual(token) else { continue }
            return .init(address: addr.text, milliseconds: end - start, failure: nil)
        }
    }

    static func tcp(_ addr: SockAddr, timeout: Double) -> ProbeResult {
        func fail(_ m: String) -> ProbeResult { .init(address: addr.text, milliseconds: nil, failure: m) }
        let fd = socket(addr.family, SOCK_STREAM, 0)
        guard fd >= 0 else { return fail(errnoText()) }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let start = now()
        if addr.withPointer({ connect(fd, $0, $1) }) != 0, errno != EINPROGRESS { return fail(errnoText()) }
        var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&p, 1, Int32(timeout * 1000)) > 0 else { return fail("Connection timed out") }
        let end = now()
        var err: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
        return err == 0 ? .init(address: addr.text, milliseconds: end - start, failure: nil)
                        : fail(String(cString: strerror(err)))
    }

    private static let timebase: Double = {
        var t = mach_timebase_info()
        mach_timebase_info(&t)
        return Double(t.numer) / Double(t.denom)
    }()

    /// Asks the kernel to stamp arriving packets, so time spent waiting for this thread to run is not counted as latency.
    static func enableTimestamps(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, 0x0800 /* SO_TIMESTAMP_MONOTONIC */, &on, 4)
    }

    /// Receives one packet and its arrival time in the same clock as `now()`.
    static func receive(_ fd: Int32, _ buf: inout [UInt8]) -> (Int, Double) {
        var control = [UInt8](repeating: 0, count: 128)
        var controlLength = 0, stamp: UInt64?
        let n: Int = buf.withUnsafeMutableBytes { b in
            control.withUnsafeMutableBytes { c in
                var iov = iovec(iov_base: b.baseAddress, iov_len: b.count)
                return withUnsafeMutablePointer(to: &iov) { v in
                    var m = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: v, msg_iovlen: 1, msg_control: c.baseAddress,
                                   msg_controllen: socklen_t(c.count), msg_flags: 0)
                    let n = recvmsg(fd, &m, 0)
                    controlLength = Int(m.msg_controllen)
                    return n
                }
            }
        }
        control.withUnsafeBytes { c in
            var o = 0
            while o + 12 <= controlLength {
                let len = Int(c.loadUnaligned(fromByteOffset: o, as: UInt32.self))
                let level = c.loadUnaligned(fromByteOffset: o + 4, as: Int32.self), type = c.loadUnaligned(fromByteOffset: o + 8, as: Int32.self)
                if level == SOL_SOCKET, type == 0x04 /* SCM_TIMESTAMP_MONOTONIC */, len >= 20 { stamp = c.loadUnaligned(fromByteOffset: o + 12, as: UInt64.self) }
                guard len >= 12 else { break }
                o += (len + 3) & ~3
            }
        }
        return (n, stamp.map { Double($0) * timebase / 1e6 } ?? now())
    }

    static func errnoText() -> String { String(cString: strerror(errno)) }

    static func checksum(_ b: [UInt8]) -> UInt16 {
        var s: UInt32 = 0
        for i in stride(from: 0, to: b.count - 1, by: 2) { s += UInt32(b[i]) << 8 | UInt32(b[i + 1]) }
        if b.count % 2 == 1 { s += UInt32(b[b.count - 1]) << 8 }
        while s >> 16 != 0 { s = (s & 0xffff) + (s >> 16) }
        return ~UInt16(s)
    }
}

public struct SockAddr: Sendable {
    var storage: sockaddr_storage
    var length: socklen_t
    public var text: String
    var family: Int32 { Int32(storage.ss_family) }

    func withPointer<R>(_ f: (UnsafePointer<sockaddr>, socklen_t) -> R) -> R {
        withUnsafePointer(to: storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { f($0, length) } }
    }

    public static func resolve(_ host: String, port: Int, numericOnly: Bool = false) -> SockAddr? {
        // AI_ADDRCONFIG can reject literals, so try a literal address first.
        if !numericOnly, let literal = resolve(host, port: port, numericOnly: true) { return literal }
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        hints.ai_flags = numericOnly ? AI_NUMERICHOST : AI_ADDRCONFIG
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, port > 0 ? String(port) : nil, &hints, &res) == 0, let ai = res else { return nil }
        defer { freeaddrinfo(res) }
        var s = sockaddr_storage()
        memcpy(&s, ai.pointee.ai_addr, Int(ai.pointee.ai_addrlen))
        return SockAddr(storage: s, length: ai.pointee.ai_addrlen,
                        text: numericText(ai.pointee.ai_addr, ai.pointee.ai_addrlen))
    }

    static func numericText(_ sa: UnsafePointer<sockaddr>, _ len: socklen_t) -> String {
        var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(sa, len, &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST) == 0 else { return "" }
        return cString(name)
    }
}

func cString(_ c: [CChar]) -> String {
    String(decoding: c.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

// MARK: - DNS

public struct DNSResult: Sendable, Equatable {
    public var server: String
    public var name: String
    public var milliseconds: Double?
    public var status: String
    public var answers: [String]
    /// The resolver did its job. NXDOMAIN counts; SERVFAIL, REFUSED and timeouts do not.
    public var succeeded: Bool
}

/// Sends one query straight to a resolver, so timings are not hidden by the mDNSResponder cache.
public enum DNSClient {
    public static func query(name: String, server: String, timeout: Double = 2) async -> DNSResult {
        await Prober.offload { querySync(name: name, server: server, timeout: timeout) }
    }

    static func encode(name: String, id: UInt16) -> [UInt8]? {
        var q: [UInt8] = [UInt8(id >> 8), UInt8(id & 255), 1, 0, 0, 1, 0, 0, 0, 0, 0, 0]
        for label in name.split(separator: ".") {
            guard label.utf8.count < 64 else { return nil }
            q.append(UInt8(label.utf8.count))
            q += label.utf8
        }
        return q.count > 12 ? q + [0, 0, 1, 0, 1] : nil
    }

    static let rcodes = ["NOERROR", "FORMERR", "SERVFAIL", "NXDOMAIN", "NOTIMP", "REFUSED"]

    static func decode(_ b: [UInt8]) -> (status: String, answers: [String])? {
        guard b.count >= 12, b[2] & 0x80 != 0 else { return nil }
        let rc = Int(b[3] & 15)
        let status = rc < rcodes.count ? rcodes[rc] : "RCODE \(rc)"
        var i = 12
        func skipName() -> Bool {
            while i < b.count {
                let l = Int(b[i])
                if l == 0 { i += 1; return true }
                if l & 0xc0 == 0xc0 { i += 2; return i <= b.count }
                i += l + 1
            }
            return false
        }
        for _ in 0..<(Int(b[4]) << 8 | Int(b[5])) {
            guard skipName() else { return (status, []) }
            i += 4
        }
        var answers: [String] = []
        for _ in 0..<(Int(b[6]) << 8 | Int(b[7])) {
            guard skipName(), i + 10 <= b.count else { break }
            let type = Int(b[i]) << 8 | Int(b[i + 1]), len = Int(b[i + 8]) << 8 | Int(b[i + 9])
            i += 10
            guard i + len <= b.count else { break }
            if type == 1, len == 4 { answers.append(b[i..<(i + 4)].map(String.init).joined(separator: ".")) }
            i += len
        }
        return (status, answers)
    }

    static func querySync(name: String, server: String, timeout: Double) -> DNSResult {
        func fail(_ s: String) -> DNSResult {
            .init(server: server, name: name, milliseconds: nil, status: s, answers: [], succeeded: false)
        }
        let id = UInt16.random(in: 1...UInt16.max)
        guard let addr = SockAddr.resolve(server, port: 53, numericOnly: true) else { return fail("Invalid resolver address") }
        guard let q = encode(name: name, id: id) else { return fail("Invalid name") }
        let fd = socket(addr.family, SOCK_DGRAM, 0)
        guard fd >= 0 else { return fail(Prober.errnoText()) }
        defer { close(fd) }
        Prober.enableTimestamps(fd)
        guard addr.withPointer({ connect(fd, $0, $1) }) == 0 else { return fail(Prober.errnoText()) }
        let start = Prober.now()
        guard send(fd, q, q.count, 0) == q.count else { return fail(Prober.errnoText()) }
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let left = timeout * 1000 - (Prober.now() - start)
            guard left > 0 else { return fail("No response") }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, Int32(left.rounded(.up))) > 0 else { continue }
            let (n, end) = Prober.receive(fd, &buf)
            guard n > 0 else { return fail(Prober.errnoText()) }
            guard n >= 12, buf[0] == UInt8(id >> 8), buf[1] == UInt8(id & 255),
                  let r = decode(Array(buf[0..<n])) else { continue }
            return .init(server: server, name: name, milliseconds: end - start, status: r.status,
                         answers: r.answers, succeeded: r.status == "NOERROR" || r.status == "NXDOMAIN")
        }
    }
}
