import Foundation
import Testing
@testable import VitalsCore

private func at(_ s: Double) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + s) }
private func tempStore() throws -> Store {
    try Store(url: FileManager.default.temporaryDirectory.appending(path: "vitals-\(UUID().uuidString)/t.sqlite"))
}

@Suite struct Parsers {
    static let log = """
    12/31/2026 08:05:53:368 [Info ]: Portal login completed with address vpn.example.com and conect method of on-demand.
    12/31/2026 08:05:56:026 [Info ]: IPSec tunnel creation finished with Gateway vpn.example.com.
    12/31/2026 09:00:00:100 [Info ]: Tunnel is down due to keep-alive timeout.
    12/31/2026 09:00:04:100 [Info ]: Retry connect failed first time
    12/31/2026 09:00:09:100 [Info ]: Tunnel is restored.
    12/31/2026 10:00:00:000 [Info ]: User disconnecting tunnel starts
    12/31/2026 10:00:00:050 [Info ]: Tunnel is down due to disconnection.
    12/31/2026 16:00:00:000 [Info ]: Tunnel is down due to disconnection.
    garbage line
    """

    @Test func globalProtectLog() {
        var s = GPSession(), u: Date?
        let e = GlobalProtect.interpret(GlobalProtect.parseLog(Self.log), session: &s, userDisconnect: &u)
        #expect(e.map(\.kind) == [.vpnConnected, .vpnDropped, .vpnRetryFailed, .vpnRestored, .vpnDisconnected, .vpnDisconnected])
        #expect(s.gateway == "vpn.example.com" && s.transport == "IPSec" && s.portal == "vpn.example.com" && !s.connected)
        #expect(e[4].title == "VPN disconnected by user")
        #expect(e[5].title == "VPN disconnected")   // no user action was logged, so none is claimed
        #expect(Calendar.current.component(.hour, from: e[0].date) == 8)
    }

    @Test func resolvers() {
        let r = ResolverConfig.parse("""
        DNS configuration

        resolver #1
          search domain[0] : example.edu
          nameserver[0] : 10.1.1.1
          nameserver[1] : 10.1.1.2
          reach    : 0x00000002 (Reachable)
          order    : 50000

        DNS configuration (for scoped queries)

        resolver #1
          nameserver[0] : 192.168.1.1
          if_index : 12 (en0)
          reach    : 0x00000000 (Not Reachable)
        """)
        #expect(r.count == 2 && r[0].servers == ["10.1.1.1", "10.1.1.2"] && r[0].searchDomains == ["example.edu"])
        #expect(r[1].isScoped && r[1].interface == "en0" && !r[1].reachable)
    }

    @Test func processTables() {
        let p = ProcessSampler.parsePS("  12     1   501   1:02.50  2048 /Applications/My App.app/Contents/MacOS/My App\n")
        #expect(p.count == 1 && p[0].row.name == "My App" && p[0].cpuTime == 62.5 && p[0].row.residentBytes == 2048 * 1024)
        #expect(ProcessSampler.seconds("2-01:00:00.5") == 2 * 86400 + 3600.5)
        let n = ProcessSampler.parseNettop(",bytes_in,bytes_out,\nGoogle Chrome H.1179,100,200,\nSignal Helper (.12,5,6,\n")
        #expect(n[1179]! == (100, 200) && n[12]! == (5, 6))
    }

    @Test func dnsWire() {
        #expect(DNSClient.encode(name: String(repeating: "a", count: 64) + ".com", id: 1) == nil)
        var r = DNSClient.encode(name: "a.com", id: 7)!
        r[2] = 0x81; r[3] = 0x80; r[7] = 1
        r += [0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 1, 2, 3, 4]
        #expect(DNSClient.decode(r)! == ("NOERROR", ["1.2.3.4"]))
        for n in 0..<r.count { _ = DNSClient.decode(Array(r[0..<n])) }   // truncation must not trap
    }

    @Test func routing() {
        func r(_ d: String, _ i: String, scoped: Bool = false) -> Route {
            Route(isIPv6: false, destination: d, gateway: "", flags: "", interface: i, isDefault: d == "default", isScoped: scoped)
        }
        let t = [r("default", "en0"), r("10.0.0.0/8", "utun4"), r("10.0.0.0/24", "en0"), r("10.9.9.9", "en7", scoped: true)]
        #expect(RouteTable.egress(for: "10.9.9.9", in: t)?.interface == "utun4")
        #expect(RouteTable.egress(for: "10.0.0.5", in: t)?.interface == "en0")
        #expect(RouteTable.egress(for: "8.8.8.8", in: t)?.isDefault == true)
    }

    @Test func redaction() {
        let s = Redactor.redact("jo on HomeNet 10.20.30.40 aa:bb:cc:dd:ee:ff 2001:db8:4580::1 at 10:42:08", secrets: ["HomeNet"])
        #expect(!s.contains("HomeNet") && s.contains("10.20.x.x") && s.contains("aa:··:··:··:··:ff") && !s.contains("4580"))
        #expect(s.contains("10:42:08"))
        let csv = Redactor.redact("10.0.0.1,10.99.7.85,en0\n172.16.20.36/32,x\n\"a 10.1.2.3 → 10.4.5.6\",fe80::1:2%en0,2001:558:feed::1,1:2:3:4:5:6:7:8,dns.10.9.8.7", secrets: [])
        for leak in ["0.0.1", "7.85", "20.36", "2.3", "5.6", "1:2%", "feed", "3:4", "8.7"] { #expect(!csv.contains(leak), "\(leak) in \(csv)") }
    }

    @Test func preferencesSurviveNewFields() {
        #expect(Preferences.decode(Data(#"{"wifiInterval":9}"#.utf8)).wifiInterval == 9)
        #expect(Preferences.decode(nil) == Preferences())
    }
}

@Suite struct Detection {
    @Test func outage() {
        var d = OutageDetector()
        #expect(d.add(ok: false, at: at(0), threshold: 3) == nil && d.add(ok: false, at: at(2), threshold: 3) == nil)
        #expect(d.add(ok: false, at: at(4), threshold: 3) == .down(since: at(0)))
        #expect(d.add(ok: false, at: at(6), threshold: 3) == nil)
        #expect(d.add(ok: true, at: at(8), threshold: 3) == .restored(since: at(0), seconds: 8))
        #expect(d.add(ok: true, at: at(10), threshold: 3) == nil)
    }

    @Test func spike() {
        var d = SpikeDetector()
        for i in 0..<20 { #expect(d.add(20, at: at(Double(i)), factor: 3, floor: 50) == nil) }
        #expect(d.add(65, at: at(21), factor: 3, floor: 50) == nil)
        #expect(d.add(200, at: at(22), factor: 3, floor: 50) == 20)
        #expect(d.add(200, at: at(23), factor: 3, floor: 50) == nil)
    }

    @Test func hold() {
        var d = HoldDetector()
        #expect(d.add(over: true, clear: false, at: at(0), hold: 10) == nil)
        #expect(d.add(over: false, clear: true, at: at(5), hold: 10) == nil)
        #expect(d.add(over: true, clear: false, at: at(6), hold: 10) == nil)
        #expect(d.add(over: true, clear: false, at: at(16), hold: 10) == .raised)
        #expect(d.add(over: false, clear: true, at: at(17), hold: 10) == nil)
        #expect(d.add(over: false, clear: true, at: at(27), hold: 10) == .cleared)
    }

    @Test func stats() {
        let s = ProbeStats([10, 20, .nan, 30].enumerated().map { Sample(t: Double($0), v: $1) }[...])
        #expect(s.lossPercent == 25 && s.average == 20 && s.jitter == 10 && s.last == 30)
        #expect(ProbeStats([]).lossPercent == nil)
    }

    @Test func correlation() {
        func e(_ t: Double, _ c: EventCategory, _ k: EventKind, _ s: EventState) -> NetEvent {
            NetEvent(id: Int64(t * 10), date: at(t), category: c, kind: k, state: s, title: k.title, source: "test")
        }
        let roam = [e(0, .wifi, .wifiRoam, .info), e(1, .gateway, .probeDown, .failure), e(2, .vpn, .vpnDropped, .failure)]
        let i = Correlator.incidents(roam + [e(500, .routing, .routeChanged, .info)])
        #expect(i.count == 1 && i[0].events.count == 3 && i[0].inferences.count == 1)
        #expect(i[0].inferences[0].statement.contains("Wi-Fi"))
        #expect(Correlator.infer([e(0, .vpn, .vpnDropped, .failure)])[0].statement.contains("isolated to the VPN"))
        #expect(Correlator.infer([e(0, .system, .wake, .info), e(3, .gateway, .probeDown, .failure)]).count == 1)
        #expect(Correlator.infer([e(0, .cpu, .cpuHigh, .warning)]).isEmpty)
    }
}

@Suite struct Storage {
    @Test func samplesRollupsAndRetention() async throws {
        let s = try tempStore()
        let now = 1_800_000_000.0
        await s.append((0..<600).map { Metric("a", now - 600 + Double($0), $0 % 10 == 0 ? .nan : 5) })
        let raw = await s.rawSamples("a", from: now - 600, to: now)
        #expect(raw.count == 600 && raw.filter(\.isLost).count == 60)
        await s.maintain(now: now, rawDays: 3, rollupDays: 90, eventDays: 90)
        let h = await s.history("a", from: now - 600, to: now, maxPoints: 5)
        #expect(!h.isEmpty && h.allSatisfy { abs($0.v - 5) < 0.001 })
        await s.maintain(now: now + 4 * 86400, rawDays: 3, rollupDays: 90, eventDays: 90)
        #expect(await s.rawSamples("a", from: 0, to: now).isEmpty)
        #expect(await !s.history("a", from: now - 86400, to: now + 4 * 86400, maxPoints: 500).isEmpty)
    }

    @Test func eventsDeduplicateAndStatesCarryIn() async throws {
        let s = try tempStore()
        let e = NetEvent(date: at(0), category: .dns, kind: .dnsFailed, state: .failure, title: "x'); DROP TABLE events;--", source: "t")
        #expect(await s.insert(e) != nil)
        #expect(await s.insert(e) == nil)
        #expect(await s.events(from: 0, to: 2e9).first?.title == e.title)
        await s.record(.init(lane: .vpn, t: 10, state: .ok))
        await s.record(.init(lane: .vpn, t: 100, state: .failed))
        #expect(await s.states(from: 50, to: 200).map(\.state) == [.ok, .failed])
    }
}

/// Compares collectors with the system's own tools on this Mac.
@Suite struct Live {
    @Test func routesMatchNetstat() async {
        let ours = RouteTable.read().filter { !$0.isIPv6 }
        let text = await Shell.run("/usr/sbin/netstat", ["-rn", "-f", "inet"]).output
        let gateways = text.split(separator: "\n").map { $0.split(separator: " ").map(String.init) }
            .filter { $0.count >= 4 && $0[0] == "default" }.map { "\($0[1])|\($0[3])" }
        #expect(Set(ours.filter(\.isDefault).filter { !$0.gateway.hasPrefix("link") }.map { "\($0.gateway)|\($0.interface)" })
            == Set(gateways.filter { !$0.hasPrefix("link") }))
        let rows = text.split(separator: "\n").dropFirst(3).map { $0.split(separator: " ").map(String.init) }
            .filter { $0.count >= 4 && !$0[2].contains("L") && !$0[2].contains("W") }
        print("routes ours \(ours.count) netstat \(rows.count)")
        #expect(abs(ours.count - rows.count) <= 2)
    }

    @Test func countersMatchNetstat() async throws {
        let before = Interfaces.counters()
        let text = await Shell.run("/usr/sbin/netstat", ["-ibn", "-I", "en0"]).output
        let after = Interfaces.counters()
        let row = try #require(text.split(separator: "\n").first { $0.contains("<Link#") }).split(separator: " ")
        let rx = try #require(UInt64(row[row.count - 5]))
        #expect(rx >= before["en0"]!.counters.rxBytes &- 4096 && rx <= after["en0"]!.counters.rxBytes + 4096)
    }

    @Test func probes() async {
        #expect(await Prober.probe(host: "127.0.0.1", method: .icmp, port: 0).milliseconds != nil)
        #expect(await Prober.probe(host: "::1", method: .icmp, port: 0).milliseconds != nil)
        // Kernel arrival stamps must share the send clock: a loopback reply is never negative or slow.
        for _ in 0..<20 { let ms = await Prober.probe(host: "127.0.0.1", method: .icmp, port: 0).milliseconds ?? -1; #expect(ms > 0 && ms < 5) }
        #expect(await Prober.probe(host: "127.0.0.1", method: .tcp, port: 1).failure == "Connection refused")
        #expect(await Prober.probe(host: "192.0.2.1", method: .icmp, port: 0, timeout: 0.4).milliseconds == nil)
        #expect(await Prober.probe(host: "no.such.host.invalid", method: .icmp, port: 0).failure == "Name resolution failed")
        print("1.1.1.1", await Prober.probe(host: "1.1.1.1", method: .icmp, port: 0))
    }

    @Test func systemSnapshot() async throws {
        let s = SystemSampler()
        #expect(await s.sample().cpu == nil)
        try await Task.sleep(for: .seconds(1))
        let x = await s.sample()
        let cpu = try #require(x.cpu), mem = try #require(x.memory)
        #expect((0...100.01).contains(cpu.total) && cpu.cores.count == ProcessInfo.processInfo.processorCount)
        #expect(mem.used <= mem.total && mem.used > mem.total / 10)
        #expect(x.disks.contains { !$0.isVirtual })
        print(x.disks.map { "disk \($0)" }.joined(separator: "\n"), x.gpu as Any, "\(Machine.cores.map(\.cluster))", Machine.volumes().map { "vol \($0.path) \($0.total) \($0.available)" }.joined(separator: "\n"), separator: "\n")
    }

    @Test func processes() async throws {
        let s = ProcessSampler()
        _ = await s.sample(network: true)
        try await Task.sleep(for: .seconds(2))
        let r = await s.sample(network: true)
        let me = try #require(r.first { $0.pid == getpid() })
        #expect(me.cpu != nil && me.footprint != nil && me.diskReadable)
        for p in r.sorted(by: { $0.cpuSort > $1.cpuSort }).prefix(4) { print(p.name, p.cpu ?? -1, p.memory >> 20, p.netTotal) }
    }

    @Test(.enabled(if: FileManager.default.isReadableFile(atPath: GlobalProtect.eventLog)))
    func globalProtect() async {
        let snap = GlobalProtect.snapshot(config: ConfigStore {}, interfaces: Interfaces.all(), routes: RouteTable.read())
        var t = LogTail(path: GlobalProtect.eventLog), s = GPSession(), u: Date?
        let ev = GlobalProtect.interpret(GlobalProtect.parseLog(t.readNew() ?? ""), session: &s, userDisconnect: &u)
        #expect(t.readNew() == nil)
        if snap.connected { #expect(snap.serviceRunning) }
        #expect(snap.connected == s.connected, "system state and client log should agree")
        print("GP connected \(snap.connected) if \(snap.tunnelInterface ?? "-") running \(snap.serviceRunning) events \(ev.count) dropped \(ev.filter { $0.kind == .vpnDropped }.count)")
        if let d = snap.dnsServers.first {
            let r = await DNSClient.query(name: "apple.com", server: d)
            print("dns", r.status, r.milliseconds ?? -1, r.answers.count)
        }
    }
}

@Suite struct WiFiChecks {
    private func net(_ id: Int, _ ssid: String, _ bssid: String, _ rssi: Int, _ ch: Int, _ band: String = "5 GHz", _ width: String = "80 MHz") -> ScannedNetwork {
        .init(id: id, ssid: ssid, bssid: bssid, rssi: rssi, channel: ch, band: band, width: width, security: "WPA2 Personal")
    }
    private func link(_ rssi: Int = -45, ch: Int = 44, band: String = "5 GHz") -> WiFiSnapshot {
        .init(interface: "en0", powerOn: true, associated: true, ssid: "Home", bssid: "02:00:00:00:10:01", rssi: rssi, noise: -92, txRate: 1200,
              channel: ch, band: band, width: "80 MHz", phy: "", security: "WPA2 Personal", country: "US")
    }

    @Test func beacon() {
        var he = [UInt8](repeating: 0, count: 22); he[0] = 35; he[18] = 0xFA; he[19] = 0xFF
        let b = BeaconInfo(elements: [0, 2, 65, 66, 11, 5, 7, 0, 128, 0, 0, 54, 3, 0, 0, 0, 61, 2, 6, 3, 70, 1, 2, 127, 3, 0, 0, 8, 255, 22] + he)
        #expect(b.clients == 7 && Int(b.utilization!) == 50 && b.streams == 2 && b.secondary == -1)
        #expect(b.fastTransition && b.bssTransition && b.neighborReports)
        #expect(BeaconInfo(elements: [11, 200, 1]) == BeaconInfo() && BeaconInfo(elements: [11]) == BeaconInfo())
    }

    @Test func channelBlocks() {
        #expect(ChannelPlan.members(44, band: "5 GHz", width: 80) == [36, 40, 44, 48])
        #expect(ChannelPlan.members(144, band: "5 GHz", width: 80) == [132, 136, 140, 144])
        #expect(ChannelPlan.members(157, band: "5 GHz", width: 40) == [157, 161])
        #expect(ChannelPlan.members(165, band: "6 GHz", width: 160).count == 8)
        #expect(ChannelPlan.span(6, band: "2.4 GHz", width: 20) == 4...8)
        #expect(ChannelPlan.members(99, band: "5 GHz", width: 80) == [99])
    }

    @Test func channelComparison() {
        let own = net(0, "Home", "02:00:00:00:10:01", -45, 44), guest = net(1, "Guest", "06:00:00:00:10:02", -45, 44)
        let l = ChannelAnalysis.loads([own, guest, net(2, "Other", "0a:11:22:33:44:55", -50, 36), net(3, "Far", "0a:11:22:33:55:66", -85, 149)], band: "5 GHz", width: 80, current: link())
        let c = l.first { $0.isCurrent }!
        #expect(c.members.first == 36 && c.radios == 1 && c.strongest == -50)   // own guest network is not a competitor
        #expect(ChannelAnalysis.quieter(l)?.members.first == 149)
        #expect(ChannelAnalysis.quieter(ChannelAnalysis.loads([own, guest], band: "5 GHz", width: 80, current: link())) == nil)
        // Measured airtime overrules signal counts, and a tidy scan has one row per network.
        var busy = own, other = net(3, "Far", "0a:11:22:33:55:66", -85, 149)
        let rival = net(2, "Other", "0a:11:22:33:44:55", -50, 36)
        func pick(_ here: Double, _ there: Double) -> Int? {
            busy.beacon.utilization = here; other.beacon.utilization = there
            return ChannelAnalysis.quieter(ChannelAnalysis.loads([busy, rival, other], band: "5 GHz", width: 80, current: link()))?.id
        }
        #expect(pick(8, 19) == nil && pick(60, 70) == nil && pick(60, 10) == 149)
        var narrow = own; narrow.width = "20 MHz"
        let t = ChannelAnalysis.tidy([narrow, guest, guest], link: link())
        #expect(t.count == 2 && t[0].width == "80 MHz")
    }

    @Test func diagnosis() {
        let slow = ProbeStats((0..<20).map { Sample(t: Double($0), v: $0 % 4 == 0 ? 120 : 5) }[...])
        func run(_ l: WiFiSnapshot, _ n: [ScannedNetwork], _ g: ProbeStats) -> [String: Finding] {
            Dictionary(uniqueKeysWithValues: WiFiDiagnosis.run(.init(link: l, networks: n, gateway: g, rates: Array(repeating: 1200, count: 20) + [286], roams: 0, lowSignal: -70)).map { ($0.title, $0) })
        }
        let own = net(0, "Home", "02:00:00:00:10:01", -45, 44)
        let a = run(link(), [own], slow)
        #expect(a["Signal"]?.state == .ok && a["Delay to router"]?.state == .degraded && a["Transmit rate"]?.state == .ok)
        #expect(a["Delay to router"]!.detail.contains("does not explain"))
        let b = run(link(-78), [own, net(1, "Home", "02:00:00:00:20:01", -50, 149)], ProbeStats([]))
        #expect(b["Signal"]?.state == .degraded && b["Access point choice"]?.state == .degraded && b["Delay to router"] == nil)
        // Airtime is shared by every name on one access point; a client count is not.
        var guest = net(2, "Guest", "06:00:00:00:10:02", -45, 44); guest.beacon.utilization = 5; guest.beacon.clients = 0
        let c = run(link(), [own, guest], slow)["Airtime in use"]
        #expect(c?.value == "5%" && c?.detail.contains("client") == false)
        #expect(Redactor.redact("abc Home", secrets: ["", "Home"]).hasPrefix("abc "))
        var off = link(); off.associated = false
        #expect(run(off, [], slow).count == 1)
    }
}

@Suite struct InterfaceAndSystem {
    private let text = """
    en0: flags=8863<UP,BROADCAST,RUNNING> mtu 1500 index 12
    \toptions=6460<TSO4,TSO6>
    \tinet6 fe80::1%en0 prefixlen 64 secured scopeid 0xc
    \tinet6 2001:db8::5 prefixlen 64 deprecated autoconf temporary
    \tinet 192.0.2.9 netmask 0xffffff00 broadcast 192.0.2.255
    \tmedia: autoselect (1000baseT <full-duplex>)
    \tstatus: active
    \tuplink rate: 223.50 Mbps [eff] / 304.20 Mbps
    \tlink quality: 100 (good)
    """
    private func iface(_ ip: [String] = ["192.0.2.9"]) -> InterfaceInfo { var i = InterfaceInfo(name: "en9", displayName: "Test", kind: .ethernet); i.isUp = true; i.isRunning = true; i.mtu = 1500; i.ipv4 = ip; return i }

    @Test func parsesDetail() {
        var d = InterfaceDetail(ifconfig: text)
        d.add(summary: "ConfigMethod : DHCP\nLeaseExpirationTime : 01/02/2027 02:16:51\nRouter : 192.0.2.1\nRouterARPVerified : TRUE\nserver_identifier (ip): 192.0.2.1\ndomain_name_server (ip_mult): {192.0.2.53, 192.0.2.54}")
        #expect(d.addresses.count == 3 && d.addresses[2].prefix == 24 && d.addresses[0].tags == ["link-local"] && d.addresses[1].tags == ["deprecated", "temporary"])
        #expect(d.media == "autoselect (1000baseT <full-duplex>)" && d.uplink == "304.20 Mbps" && d.broadcast == "192.0.2.255" && d.flags.contains("RUNNING"))
        #expect(InterfaceDetail.serviceOrder("(1) Dock\n(Hardware Port: Dock, Device: en5)\n\n(*) Bridge\n(Hardware Port: Bridge, Device: bridge0)\n\n(2) Wi-Fi\n(Hardware Port: Wi-Fi, Device: en0)\n") == ["en5", "en0"])
        #expect(d.router == "192.0.2.1" && d.routerVerified == true && d.dhcpDNS.count == 2 && d.leaseEnd != nil)
    }

    @Test func diagnosesInterface() {
        func state(_ i: InterfaceInfo, _ d: InterfaceDetail, _ r: InterfaceChecks.Results?) -> [String: LaneState] { Dictionary(uniqueKeysWithValues: InterfaceChecks.evaluate(i, d, r, isPrimary: true).map { ($0.title, $0.state) }) }
        var d = InterfaceDetail(ifconfig: text); d.router = "192.0.2.1"
        let good = PingResult("5 packets transmitted, 5 packets received, 0.0% packet loss\nround-trip min/avg/max/stddev = 1.0/2.0/3.0/0.1 ms")!, none = PingResult("5 packets transmitted, 0 packets received, 100.0% packet loss")!
        #expect(good.average == 2 && none.average == nil)
        var r = InterfaceChecks.Results(); r.router = good; r.internet = good; r.fullSize = none; r.openWeb = false
        let a = state(iface(), d, r)
        #expect(a["Router"] == .ok && a["Internet"] == .ok && a["Full-size packets"] == .degraded && a["Web access"] == .degraded)
        r.router = none; r.internet = none
        #expect(state(iface(), d, r)["Router"] == .failed)
        d.routerVerified = true
        #expect(state(iface(), d, r)["Router"] == .degraded)
        #expect(state(iface(["169.254.3.4"]), InterfaceDetail(ifconfig: "en9: flags=1<UP>\n\tinet 169.254.3.4 netmask 0xffff0000"), nil)["Address"] == .failed)
        #expect(state(iface(), InterfaceDetail(ifconfig: "en9: flags=1<UP>\n\tstatus: inactive"), nil) == ["Link": .inactive])
    }

    @Test func health() {
        var f = HealthFacts(); f.smart = "Failing"; f.panics = 1; f.fileVault = false; f.crashes = ["A": 6]; f.batteryHealth = "Good"
        let s = Dictionary(uniqueKeysWithValues: SystemHealth.run(f, snapshot: nil, startup: nil, lowDisk: 20, uptime: 40 * 86400).map { ($0.title, $0.state) })
        #expect(s["Drive health"] == .failed && s["System crashes, 7 days"] == .failed && s["Disk encryption"] == .degraded && s["App crashes, 7 days"] == .degraded && s["Battery"] == .ok && s["Time since restart"] == .degraded)
        #expect(SystemInfo.words("spdisplays_no_devices") == "No devices" && SystemInfo.words("Apple M5") == "Apple M5")
    }

    @Test func liveSystemInfo() async {
        let (s, f) = await SystemInfo.load()
        #expect(Set(["Hardware", "macOS", "Memory", "Storage", "Security"]).isSubset(of: Set(s.map(\.title))))
        #expect(f.sip != nil && f.fileVault != nil && f.smart != nil)
        let exposed = s.flatMap(\.rows).filter { ($0.label.contains("erial") || $0.label.contains("UUID")) && !$0.isPrivate }
        #expect(exposed.isEmpty)
    }

    @Test func liveInterfaceProbe() async throws {
        guard let i = Interfaces.all().first(where: { $0.kind == .wifi && $0.isActive }) else { return }
        let d = await InterfaceDetail.read(i.name), r = await InterfaceChecks.probe(i, d)
        #expect(Set(d.addresses.filter { !$0.isIPv6 }.map(\.address)) == Set(i.ipv4) && d.router != nil && d.priority != nil)
        #expect(r.router != nil && r.internet?.sent == 5 && r.fullSize != nil)
    }
}
