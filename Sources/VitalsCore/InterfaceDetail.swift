import Foundation

public struct InterfaceAddress: Sendable, Equatable, Identifiable {
    public var address: String, prefix: Int, isIPv6: Bool
    /// Such as "temporary" or "deprecated", as the kernel marks them.
    public var tags: [String]
    public var id: String { address }
}

/// Settings and state for one interface, from ifconfig, ipconfig and the network service list.
public struct InterfaceDetail: Sendable, Equatable {
    public var addresses: [InterfaceAddress] = []
    public var flags: [String] = [], offloads: [String] = []
    public var broadcast: String?, media: String?, status: String?, quality: String?, uplink: String?, downlink: String?, maxMTU: Int?
    public var method: String?, router: String?, routerVerified: Bool?, dhcpServer: String?, leaseStart: Date?, leaseEnd: Date?, dhcpDNS: [String] = [], domain: String?
    /// Position in the network service order; lower is preferred.
    public var priority: Int?, services = 0
    public init() {}

    public init(ifconfig s: String) {
        func list(_ l: String) -> [String] { l.firstIndex(of: "<").flatMap { a in l.firstIndex(of: ">").map { l[l.index(after: a)..<$0].split(separator: ",").map(String.init) } } ?? [] }
        for (n, raw) in s.split(separator: "\n").enumerated() {
            let l = raw.trimmingCharacters(in: .whitespaces), w = l.split(separator: " ").map(String.init)
            func after(_ k: String) -> String? { w.firstIndex(of: k).flatMap { $0 + 1 < w.count ? w[$0 + 1] : nil } }
            func value(_ k: String) -> String? { l.hasPrefix(k) ? l.dropFirst(k.count).trimmingCharacters(in: .whitespaces) : nil }
            if n == 0 { flags = list(l) }
            else if l.hasPrefix("options=") { offloads = list(l) }
            else if l.hasPrefix("inet "), w.count > 1 {
                let bits = after("netmask").flatMap { UInt32($0.dropFirst(2), radix: 16) }?.nonzeroBitCount ?? 32
                addresses.append(.init(address: w[1], prefix: bits, isIPv6: false, tags: w[1].hasPrefix("169.254.") ? ["self-assigned"] : []))
                broadcast = broadcast ?? after("broadcast")
            } else if l.hasPrefix("inet6 "), w.count > 1 {
                let a = String(w[1].split(separator: "%")[0])
                addresses.append(.init(address: a, prefix: after("prefixlen").flatMap { Int($0) } ?? 128, isIPv6: true,
                                       tags: (a.hasPrefix("fe80") ? ["link-local"] : []) + w.filter { ["temporary", "deprecated", "tentative", "duplicated", "detached", "dynamic"].contains($0) }))
            } else if let v = value("media:") { media = v } else if let v = value("status:") { status = v }
            else if let v = value("link quality:") { quality = v } else if let v = value("max mtu:") { maxMTU = Int(v) }
            else if let v = value("uplink rate:") { uplink = v.components(separatedBy: " / ").last?.replacingOccurrences(of: " [max]", with: "") }
            else if let v = value("downlink rate:") { downlink = v.components(separatedBy: " / ").last?.replacingOccurrences(of: " [max]", with: "") }
        }
    }

    public mutating func add(summary s: String) {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "MM/dd/yyyy HH:mm:ss"
        for raw in s.split(separator: "\n") {
            let l = raw.trimmingCharacters(in: .whitespaces)
            func value(_ k: String) -> String? { l.hasPrefix(k) ? l.dropFirst(k.count).trimmingCharacters(in: .whitespaces) : nil }
            if let v = value("ConfigMethod :") { method = method ?? v } else if let v = value("LeaseStartTime :") { leaseStart = f.date(from: v) }
            else if let v = value("LeaseExpirationTime :") { leaseEnd = f.date(from: v) } else if let v = value("Router :") { router = router ?? v }
            else if let v = value("RouterARPVerified :") { routerVerified = v == "TRUE" } else if let v = value("server_identifier (ip):") { dhcpServer = v }
            else if let v = value("domain_name (string):") { domain = v }
            else if let v = value("domain_name_server (ip_mult):") { dhcpDNS = v.trimmingCharacters(in: ["{", "}"]).components(separatedBy: ", ").filter { !$0.isEmpty } }
        }
    }

    public static func read(_ name: String) async -> InterfaceDetail {
        async let a = Shell.run("/sbin/ifconfig", ["-v", name], timeout: 5)
        async let b = Shell.run("/usr/sbin/ipconfig", ["getsummary", name], timeout: 5)
        async let c = Shell.run("/usr/sbin/networksetup", ["-listnetworkserviceorder"], timeout: 5)
        var d = InterfaceDetail(ifconfig: await a.output)
        d.add(summary: await b.output)
        let order = serviceOrder(await c.output)
        d.services = order.count
        d.priority = order.firstIndex(of: name).map { $0 + 1 }
        return d
    }

    /// Interfaces of enabled network services, most preferred first. Read from networksetup because the
    /// stored configuration also holds services that System Settings hides. Disabled ones are marked "(*)".
    static func serviceOrder(_ s: String) -> [String] {
        var out: [String] = [], enabled = false
        for l in s.split(separator: "\n") {
            if let m = l.firstMatch(of: /^\(Hardware Port: .*, Device: (.*)\)$/) { if enabled { out.append(String(m.output.1)) } }
            else if l.hasPrefix("(") { enabled = !l.hasPrefix("(*)") }
        }
        return out
    }
}

public struct PingResult: Sendable, Equatable {
    public var sent: Int, received: Int, average: Double?
    public init?(_ s: String) {
        guard let m = s.firstMatch(of: /(\d+) packets transmitted, (\d+) packets received/) else { return nil }
        sent = Int(m.output.1)!; received = Int(m.output.2)!
        average = s.firstMatch(of: /= [\d.]+\/([\d.]+)\//).flatMap { Double($0.output.1) }
    }
}

/// Active tests on one interface, run only when asked. All traffic is sent through that interface.
public enum InterfaceChecks {
    public struct Results: Sendable {
        public var router: PingResult?, internet: PingResult?, fullSize: PingResult?
        public var dns: [(server: String, result: DNSResult)] = []
        /// true when Apple's test page came back unchanged, false when something else answered, nil when nothing did.
        public var openWeb: Bool?
        public init() {}
    }

    public static func probe(_ i: InterfaceInfo, _ d: InterfaceDetail) async -> Results {
        var r = Results()
        guard i.isActive, !i.ipv4.isEmpty else { return r }
        func ping(_ host: String, _ extra: [String] = []) async -> PingResult? {
            PingResult(await Shell.run("/sbin/ping", ["-c", "5", "-i", "0.2", "-W", "1500", "-t", "6", "-b", i.name] + extra + [host], timeout: 8).output)
        }
        async let router = d.router == nil ? nil : ping(d.router!)
        async let internet = ping("1.1.1.1")
        async let full = ping("1.1.1.1", ["-D", "-s", "\(max(56, i.mtu - 28))"])
        async let web = Shell.run("/usr/bin/curl", ["-s", "--max-time", "6", "--interface", i.name, "http://captive.apple.com/hotspot-detect.html"], timeout: 8)
        for s in d.dhcpDNS.prefix(2) { r.dns.append((s, await DNSClient.query(name: "apple.com", server: s))) }
        r.router = await router; r.internet = await internet; r.fullSize = await full
        let page = await web.output
        r.openWeb = page.isEmpty ? nil : page.contains("Success")
        return r
    }

    public static func evaluate(_ i: InterfaceInfo, _ d: InterfaceDetail, _ r: Results?, isPrimary: Bool, now: Date = .now) -> [Finding] {
        var out: [Finding] = []
        func add(_ t: String, _ v: String, _ s: LaneState, _ x: String) { out.append(.init(title: t, value: v, state: s, detail: x)) }
        let link = i.isRunning && d.status != "inactive"
        add("Link", !i.isUp ? "Off" : link ? "Connected" : "No link", link && i.isUp ? .ok : .inactive,
            !i.isUp ? "The interface is turned off." : link ? (d.media.map { "Media: \($0)." } ?? "The interface is up and running.") : "Nothing is connected, or the cable, port or adapter is faulty. Try another cable or port.")
        guard i.isUp, link else { return out }

        let v4 = d.addresses.filter { !$0.isIPv6 }, tunnel = i.kind == .tunnel
        if v4.contains(where: { $0.tags.contains("self-assigned") }) { add("Address", "Self-assigned", .failed, "No DHCP server answered, so the Mac made up an address that reaches nothing beyond this link. Check the router or cable, then reconnect.") }
        else if let a = v4.first { add("Address", "\(a.address)/\(a.prefix)", .ok, "Assigned by \(d.method ?? (tunnel ? "the VPN" : "the system")).") }
        else { add("Address", d.addresses.contains { $0.isIPv6 && !$0.tags.contains("link-local") } ? "IPv6 only" : "None", .inactive, "No IPv4 address is assigned.") }
        if d.addresses.contains(where: { $0.tags.contains("duplicated") }) { add("Duplicate address", "Found", .failed, "Another device already uses one of this Mac's IPv6 addresses.") }
        if let e = d.leaseEnd {
            let left = e.timeIntervalSince(now), hours = Int(left / 3600)
            add("DHCP lease", left < 0 ? "Expired" : hours >= 48 ? "\(hours / 24) days left" : hours > 0 ? "\(hours) h left" : "\(Int(left / 60)) min left", left < 0 ? .failed : .ok,
                left < 0 ? "The address should have been renewed. Reconnecting requests a new one." : "From \(d.dhcpServer ?? "an unnamed server"). macOS renews it automatically halfway through.")
        }
        let c = i.counters, packets = c.rxPackets + c.txPackets, errors = c.rxErrors + c.txErrors
        let share = packets > 0 ? Double(errors) / Double(packets) * 100 : 0
        add("Interface errors", "\(errors)", share > 0.1 && errors > 100 ? .degraded : .ok,
            errors == 0 ? "None since the Mac started." : String(format: "%.4f%% of packets since the Mac started. ", share) + (share > 0.1 ? "This often points to a cable, port or adapter." : "Too few to matter."))
        if let p = d.priority { add("Service order", "\(p) of \(d.services)", .ok, isPrimary ? "This interface carries the default route." : "Another interface or the VPN carries the default route. Change the order in System Settings > Network.") }

        guard let r else { return out }
        if d.router != nil {
            let ok = (r.router?.received ?? 0) > 0
            add("Router", ok ? "\(r.router!.received) of \(r.router!.sent) replies" + (r.router!.average.map { String(format: ", %.0f ms", $0) } ?? "") : "No reply", ok ? (r.router!.received < r.router!.sent ? .degraded : .ok) : d.routerVerified == true ? .degraded : .failed,
                ok ? "\(d.router!) answers." : d.routerVerified == true ? "\(d.router!) is present on the link but does not answer ping. Some routers are set not to." : "\(d.router!) does not answer. The problem is on this Mac, the link or the router.")
        }
        let net = (r.internet?.received ?? 0) > 0
        if let p = r.internet {
            add("Internet", net ? "\(p.received) of \(p.sent) replies" + (p.average.map { String(format: ", %.0f ms", $0) } ?? "") : "No reply", net ? (p.received < p.sent ? .degraded : .ok) : tunnel ? .inactive : .failed,
                net ? "1.1.1.1 answers through \(i.name)." : tunnel ? "Expected if this VPN carries only some destinations." : "1.1.1.1 does not answer through \(i.name). If the router answers, the fault is beyond it or ping is blocked.")
        }
        if net, let p = r.fullSize { add("Full-size packets", p.received > 0 ? "Pass" : "Blocked", p.received > 0 ? .ok : .degraded, p.received > 0 ? "Packets of \(i.mtu) bytes cross without being split." : "Small packets pass but \(i.mtu)-byte ones do not. Some sites may hang. The path may need a smaller MTU, or something may be filtering large pings.") }
        for x in r.dns { add("DNS \(x.server)", x.result.succeeded ? String(format: "%.0f ms", x.result.milliseconds ?? 0) : "Failed", x.result.succeeded ? .ok : .degraded, x.result.succeeded ? "Resolved apple.com." : "This server, supplied by DHCP, did not resolve apple.com. If the VPN is on, it may block it.") }
        if net || r.openWeb != nil { add("Web access", r.openWeb == nil ? "No answer" : r.openWeb! ? "Open" : "Intercepted", r.openWeb == true ? .ok : .degraded, r.openWeb == nil ? "Apple's test page did not load through \(i.name)." : r.openWeb! ? "Apple's test page loads unchanged." : "Another page replaced Apple's test page. A sign-in page is probably waiting; open a browser to see it.") }
        return out
    }
}
