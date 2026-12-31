import Foundation
import SystemConfiguration

// MARK: - Interfaces

public struct InterfaceCounters: Sendable, Equatable {
    public var rxBytes: UInt64 = 0, txBytes: UInt64 = 0, rxPackets: UInt64 = 0, txPackets: UInt64 = 0
    public var rxErrors: UInt64 = 0, txErrors: UInt64 = 0, rxDrops: UInt64 = 0, collisions: UInt64 = 0
}

public struct InterfaceInfo: Sendable, Identifiable, Equatable {
    public enum Kind: String, Sendable { case wifi = "Wi-Fi", ethernet = "Ethernet", tunnel = "Tunnel", bridge = "Bridge",
                                         loopback = "Loopback", peer = "Apple peer-to-peer", other = "Other" }
    public var name: String
    public var displayName: String
    public var kind: Kind
    public var isUp = false
    public var isRunning = false
    public var mtu = 0
    public var mac = ""
    public var ipv4: [String] = []
    public var ipv6: [String] = []
    public var linkSpeed: UInt64 = 0
    public var counters = InterfaceCounters()
    public var id: String { name }
    /// Up and carrying an address other than IPv6 link-local.
    public var isActive: Bool {
        isUp && isRunning && kind != .loopback && (!ipv4.isEmpty || ipv6.contains { !$0.hasPrefix("fe80") })
    }
}

public enum Interfaces {
    static func displayNames() -> [String: (String, String)] {
        var out: [String: (String, String)] = [:]
        for i in (SCNetworkInterfaceCopyAll() as? [SCNetworkInterface]) ?? [] {
            guard let bsd = SCNetworkInterfaceGetBSDName(i) as String? else { continue }
            out[bsd] = (SCNetworkInterfaceGetLocalizedDisplayName(i) as String? ?? bsd,
                        SCNetworkInterfaceGetInterfaceType(i) as String? ?? "")
        }
        return out
    }

    static func kind(_ name: String, _ type: String) -> InterfaceInfo.Kind {
        if type == kSCNetworkInterfaceTypeIEEE80211 as String { return .wifi }
        if name.hasPrefix("lo") { return .loopback }
        if ["utun", "ipsec", "ppp", "gif", "stf", "tun", "tap"].contains(where: name.hasPrefix) { return .tunnel }
        if name.hasPrefix("bridge") { return .bridge }
        if ["awdl", "llw", "ap", "anpi"].contains(where: name.hasPrefix) { return .peer }
        return name.hasPrefix("en") ? .ethernet : .other
    }

    /// Exact 64-bit counters from the interface MIB. NET_RT_IFLIST2 looks equivalent, but current macOS truncates its
    /// byte counters to 32 bits and rounds them, which breaks rates every 4 GB.
    public static func counters() -> [String: (counters: InterfaceCounters, mtu: Int, speed: UInt64)] {
        var out: [String: (InterfaceCounters, Int, UInt64)] = [:]
        var count: Int32 = 0
        var len = MemoryLayout<Int32>.size
        var mib = [CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_SYSTEM, IFMIB_IFCOUNT]
        guard sysctl(&mib, 5, &count, &len, nil, 0) == 0, count > 0 else { return [:] }
        for i in 1...count {
            var row = [CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFDATA, i, IFDATA_GENERAL]
            var m = ifmibdata()
            len = MemoryLayout<ifmibdata>.size
            guard sysctl(&row, 6, &m, &len, nil, 0) == 0 else { continue }
            let d = m.ifmd_data
            out[indexName(UInt32(i))] = (InterfaceCounters(
                rxBytes: d.ifi_ibytes, txBytes: d.ifi_obytes, rxPackets: d.ifi_ipackets, txPackets: d.ifi_opackets,
                rxErrors: d.ifi_ierrors, txErrors: d.ifi_oerrors, rxDrops: d.ifi_iqdrops,
                collisions: d.ifi_collisions), Int(d.ifi_mtu), d.ifi_baudrate)
        }
        return out
    }

    public static func all() -> [InterfaceInfo] {
        let names = displayNames(), stats = counters()
        var out: [String: InterfaceInfo] = [:]
        var order: [String] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var cur = head
        while let p = cur {
            defer { cur = p.pointee.ifa_next }
            let name = String(cString: p.pointee.ifa_name)
            if out[name] == nil {
                let (display, type) = names[name] ?? (name, "")
                var i = InterfaceInfo(name: name, displayName: display, kind: kind(name, type))
                i.isUp = p.pointee.ifa_flags & UInt32(IFF_UP) != 0
                i.isRunning = p.pointee.ifa_flags & UInt32(IFF_RUNNING) != 0
                if let s = stats[name] { i.counters = s.counters; i.mtu = s.mtu; i.linkSpeed = s.speed }
                out[name] = i
                order.append(name)
            }
            guard let sa = p.pointee.ifa_addr else { continue }
            switch Int32(sa.pointee.sa_family) {
            case AF_INET: out[name]!.ipv4.append(SockAddr.numericText(sa, socklen_t(sa.pointee.sa_len)))
            case AF_INET6: out[name]!.ipv6.append(SockAddr.numericText(sa, socklen_t(sa.pointee.sa_len)))
            case AF_LINK:
                let bytes = UnsafeRawBufferPointer(start: sa, count: Int(sa.pointee.sa_len))
                let nlen = Int(bytes[5]), alen = Int(bytes[6])
                if alen == 6, bytes.count >= 8 + nlen + alen {
                    out[name]!.mac = bytes[(8 + nlen)..<(8 + nlen + alen)].map { String(format: "%02x", $0) }.joined(separator: ":")
                }
            default: break
            }
        }
        return order.compactMap { out[$0] }
    }
}

func indexName(_ i: UInt32) -> String {
    var b = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
    return if_indextoname(i, &b) == nil ? "" : cString(b)
}

func routeSysctl(family: Int32, op: Int32) -> [UInt8]? {
    var mib = [CTL_NET, PF_ROUTE, 0, family, op, 0]
    for _ in 0..<3 {   // the table can grow between the size query and the read
        var need = 0
        guard sysctl(&mib, 6, nil, &need, nil, 0) == 0, need > 0 else { return nil }
        need += need / 4 + 1024
        var buf = [UInt8](repeating: 0, count: need)
        if sysctl(&mib, 6, &buf, &need, nil, 0) == 0 { return Array(buf[0..<need]) }
    }
    return nil
}

// MARK: - Routes

public struct Route: Sendable, Hashable, Identifiable {
    public var isIPv6: Bool
    public var destination: String
    public var gateway: String
    public var flags: String
    public var interface: String
    public var isDefault: Bool
    public var isScoped: Bool
    public var id: String { "\(destination)|\(gateway)|\(interface)|\(flags)" }
}

public enum RouteTable {
    private static let letters: [(Int32, Character)] = [
        (0x1, "U"), (0x2, "G"), (0x4, "H"), (0x8, "R"), (0x10, "D"), (0x20, "M"), (0x100, "C"), (0x400, "L"), (0x800, "S"),
        (0x10000, "c"), (0x20000, "W"), (0x1000, "B"), (0x1000000, "I"), (0x4000000, "i"), (0x40000000, "g"),
    ]

    /// Routes read from the kernel. Neighbour (ARP/NDP) and cloned host entries are left out.
    public static func read() -> [Route] {
        [AF_INET, AF_INET6].flatMap { family -> [Route] in
            guard let buf = routeSysctl(family: family, op: NET_RT_DUMP) else { return [] }
            return parse(buf, v6: family == AF_INET6)
        }
    }

    static func parse(_ buf: [UInt8], v6: Bool) -> [Route] {
        var out: [Route] = []
        let hdr = MemoryLayout<rt_msghdr>.size
        buf.withUnsafeBytes { raw in
            var off = 0
            while off + hdr <= raw.count {
                let m = raw.loadUnaligned(fromByteOffset: off, as: rt_msghdr.self)
                let end = off + Int(m.rtm_msglen)
                guard m.rtm_msglen > 0, end <= raw.count else { break }
                defer { off = end }
                if m.rtm_flags & (0x400 | 0x20000) != 0 { continue }
                var p = off + hdr
                var parts: [Int: [UInt8]] = [:]
                for bit in 0..<8 where m.rtm_addrs & (1 << bit) != 0 && p < end {
                    let len = Int(raw[p])
                    parts[bit] = Array(raw[p..<min(end, p + len)])
                    p += len == 0 ? 4 : (len + 3) & ~3
                }
                guard let dst = parts[0] else { continue }
                let host = m.rtm_flags & 0x4 != 0
                let prefix = host ? (v6 ? 128 : 32) : prefixLength(parts[2] ?? [], v6: v6)
                let addr = text(dst, v6: v6)
                let isDefault = prefix == 0 && (addr == "0.0.0.0" || addr == "::" )
                out.append(Route(isIPv6: v6,
                                 destination: isDefault ? "default" : host ? addr : "\(addr)/\(prefix)",
                                 gateway: gatewayText(parts[1] ?? []),
                                 flags: String(letters.filter { m.rtm_flags & $0.0 != 0 }.map(\.1)),
                                 interface: indexName(UInt32(m.rtm_index)),
                                 isDefault: isDefault, isScoped: m.rtm_flags & 0x1000000 != 0))
            }
        }
        return out
    }

    static func prefixLength(_ mask: [UInt8], v6: Bool) -> Int {
        let start = v6 ? 8 : 4
        guard mask.count > start else { return 0 }
        return mask[start..<min(mask.count, start + (v6 ? 16 : 4))].reduce(0) { $0 + $1.nonzeroBitCount }
    }

    static func text(_ sa: [UInt8], v6: Bool) -> String {
        let start = v6 ? 8 : 4, n = v6 ? 16 : 4
        var a = [UInt8](repeating: 0, count: n)
        for i in 0..<n where start + i < sa.count { a[i] = sa[start + i] }
        guard v6 else { return a.map(String.init).joined(separator: ".") }
        // The kernel embeds the scope id in bytes 2-3 of link-local addresses.
        var scope = ""
        if a[0] == 0xfe && a[1] & 0xc0 == 0x80 || a[0] == 0xff && a[1] & 0x0f <= 2 {
            let idx = UInt32(a[2]) << 8 | UInt32(a[3])
            if idx != 0 { scope = "%" + indexName(idx) }
            a[2] = 0; a[3] = 0
        }
        var s = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        inet_ntop(AF_INET6, a, &s, socklen_t(s.count))
        return cString(s) + scope
    }

    static func gatewayText(_ sa: [UInt8]) -> String {
        guard sa.count > 1 else { return "" }
        switch Int32(sa[1]) {
        case AF_INET: return text(sa, v6: false)
        case AF_INET6: return text(sa, v6: true)
        case AF_LINK where sa.count >= 4:
            return "link#\(Int(sa[2]) | Int(sa[3]) << 8)"
        default: return ""
        }
    }

    /// Longest-prefix IPv4 match, ignoring interface-scoped entries.
    public static func egress(for address: String, in routes: [Route]) -> Route? {
        guard let a = ipv4(address) else { return nil }
        var best: (Int, Route)?
        for r in routes where !r.isIPv6 && !r.isScoped {
            let parts = r.isDefault ? ["0.0.0.0", "0"] : r.destination.split(separator: "/").map(String.init)
            guard let net = ipv4(parts[0]) else { continue }
            let len = parts.count > 1 ? Int(parts[1]) ?? 32 : 32
            let mask: UInt32 = len == 0 ? 0 : ~0 << UInt32(32 - len)
            if a & mask == net & mask, len > (best?.0 ?? -1) { best = (len, r) }
        }
        return best?.1
    }

    static func ipv4(_ s: String) -> UInt32? {
        let p = s.split(separator: ".").compactMap { UInt8($0) }
        return p.count == 4 ? p.reduce(0) { $0 << 8 | UInt32($1) } : nil
    }
}

// MARK: - Resolvers

public struct Resolver: Sendable, Identifiable, Equatable {
    public var number: Int
    public var domain = ""
    public var searchDomains: [String] = []
    public var servers: [String] = []
    public var interface = ""
    public var options = ""
    public var order = 0
    public var isScoped = false
    public var reachable = true
    public var id: String { "\(isScoped ? "s" : "d")\(number)" }
}

public enum ResolverConfig {
    public static func read() async -> [Resolver] {
        parse(await Shell.run("/usr/sbin/scutil", ["--dns"]).output)
    }

    static func parse(_ text: String) -> [Resolver] {
        var out: [Resolver] = []
        var scoped = false
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.contains("for scoped queries") { scoped = true; continue }
            if line.hasPrefix("resolver #") {
                out.append(Resolver(number: Int(line.dropFirst(10)) ?? 0, isScoped: scoped))
                continue
            }
            guard !out.isEmpty, let colon = line.range(of: " : ") else { continue }
            let key = line[..<colon.lowerBound].trimmingCharacters(in: .whitespaces)
            let value = line[colon.upperBound...].trimmingCharacters(in: .whitespaces)
            let i = out.count - 1
            if key.hasPrefix("nameserver") { out[i].servers.append(value) }
            else if key.hasPrefix("search domain") { out[i].searchDomains.append(value) }
            else if key == "domain" { out[i].domain = value }
            else if key == "options" { out[i].options = value }
            else if key == "order" { out[i].order = Int(value) ?? 0 }
            else if key == "reach" { out[i].reachable = !value.contains("Not Reachable") }
            else if key == "if_index", let a = value.firstIndex(of: "("), let b = value.firstIndex(of: ")") {
                out[i].interface = String(value[value.index(after: a)..<b])
            }
        }
        return out
    }
}

// MARK: - Dynamic store

public struct PrimaryNetwork: Sendable, Equatable {
    public init() {}
    public var interface: String?
    public var router: String?
    public var routerV6: String?
    public var service: String?
}

/// Reads SystemConfiguration and reports changes, so configuration is refreshed on demand rather than by fast polling.
public final class ConfigStore: @unchecked Sendable {
    private let store: SCDynamicStore?
    private let onChange: @Sendable () -> Void
    private let queue = DispatchQueue(label: "vitals.scstore", qos: .utility)

    public init(onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
        final class Box { let f: @Sendable () -> Void; init(_ f: @escaping @Sendable () -> Void) { self.f = f } }
        var ctx = SCDynamicStoreContext(version: 0, info: Unmanaged.passRetained(Box(onChange)).toOpaque(),
                                        retain: nil, release: nil, copyDescription: nil)
        store = SCDynamicStoreCreate(nil, "BetterVitals" as CFString, { _, _, info in
            if let info { Unmanaged<Box>.fromOpaque(info).takeUnretainedValue().f() }
        }, &ctx)
        guard let store else { return }
        let patterns = ["State:/Network/Global/.*", "State:/Network/Interface/[^/]+/(Link|IPv4|IPv6)",
                        "State:/Network/Service/[^/]+/(DNS|IPv4)"]
        SCDynamicStoreSetNotificationKeys(store, nil, patterns as CFArray)
        SCDynamicStoreSetDispatchQueue(store, queue)
    }

    public func dictionary(_ key: String) -> [String: Any]? {
        store.flatMap { SCDynamicStoreCopyValue($0, key as CFString) as? [String: Any] }
    }

    public func primary() -> PrimaryNetwork {
        let v4 = dictionary("State:/Network/Global/IPv4"), v6 = dictionary("State:/Network/Global/IPv6")
        var p = PrimaryNetwork()
        p.interface = (v4 ?? v6)?["PrimaryInterface"] as? String
        p.router = v4?["Router"] as? String
        p.routerV6 = v6?["Router"] as? String
        p.service = (v4 ?? v6)?["PrimaryService"] as? String
        return p
    }

    public func activeDNSServers() -> [String] {
        dictionary("State:/Network/Global/DNS")?["ServerAddresses"] as? [String] ?? []
    }
}
