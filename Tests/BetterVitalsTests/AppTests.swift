import AppKit
import Testing
@testable import BetterVitals
@testable import VitalsCore

@Suite struct Tools {
    private func tool(_ id: String) -> ToolSpec { Toolbox.all.first { $0.id == id }! }
    private func values(_ t: ToolSpec, _ extra: [String: String]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: t.fields.map { ($0.id, $0.initial) }).merging(extra) { $1 }
    }

    @Test func rejectsUnsafeInput() {
        for t in Toolbox.all where t.fields.contains(where: { $0.id == "host" }) {
            for bad in ["", "-oProxyCommand=x", "a b", "a;ls", "$(id)", "`id`", "@1.1.1.1", "+trace"] {
                #expect(throws: ToolError.self, "\(t.id) accepted \(bad)") { try t.build(values(t, ["host": bad])) }
            }
        }
        #expect(throws: ToolError.self) { try tool("http").build(values(tool("http"), ["url": "file:///etc/passwd"])) }
        #expect(throws: ToolError.self) { try tool("tcp").build(values(tool("tcp"), ["host": "a.com", "ports": "1-65535"])) }
        #expect(throws: ToolError.self) { try tool("dig").build(values(tool("dig"), ["host": "a.com", "server": "-f/etc/passwd"])) }
    }

    /// Runs every tool for real through the same session the UI uses. networkQuality is left out as it moves a lot of data.
    @Test(arguments: [
        ("ping", ["host": "127.0.0.1", "count": "2", "interval": "0.2"], "0.0% packet loss"),
        ("ping", ["host": "::1", "count": "2", "interval": "0.2", "v6": "1"], "0.0% packet loss"),
        ("traceroute", ["host": "1.1.1.1", "hops": "3", "probes": "1"], " 1  "),
        ("tcp", ["host": "1.1.1.1", "ports": "443"], "succeeded"), ("route", ["host": "1.1.1.1"], "interface:"),
        ("dig", ["host": "apple.com"], "NOERROR"), ("dig", ["host": "1.1.1.1", "reverse": "1", "short": "1"], "one.one"),
        ("nslookup", ["host": "apple.com", "server": "1.1.1.1"], "Address"), ("host", ["host": "apple.com"], "has address"),
        ("dscache", ["host": "apple.com"], "ip_address"), ("whois", ["host": "example.com"], "IANA"),
        ("http", ["url": "https://www.apple.com", "head": "1"], "first byte"), ("tls", ["host": "www.apple.com"], "BEGIN CERTIFICATE"),
        ("netstat", ["listen": "1"], "LISTEN"), ("arp", [:], "at "), ("ndp", [:], "Neighbor"), ("ifconfig", ["iface": "lo0"], "127.0.0.1"),
        ("dhcp", [:], "yiaddr"), ("vmstat", [:], "Mach Virtual Memory"), ("iostat", [:], "disk0"),
        ("order", [:], "Device:"), ("proxy", [:], "dictionary"), ("lsof", [:], "LISTEN"), ("log", ["minutes": "1"], "Timestamp"),
        ("sample", ["pid": "\(ProcessInfo.processInfo.processIdentifier)", "seconds": "1"], "Call graph"), ("assertions", [:], "Assertion status"), ("diskinfo", [:], "APFS"), ("apfs", [:], "Container"),
        ("capture", ["iface": "lo0", "count": "2", "filter": "icmp"], "ICMP echo"),
    ] as [(String, [String: String], String)])
    func runs(_ id: String, _ v: [String: String], _ expected: String) async throws {
        let s = ToolSession(), t = tool(id)
        s.values[id] = v
        s.run(t)
        #expect(s.isRunning, "\(s.status)")
        if id == "capture" {   // give it something to capture
            try await Task.sleep(for: .milliseconds(700))
            _ = await Shell.run("/sbin/ping", ["-c", "3", "-i", "0.2", "127.0.0.1"])
        }
        for _ in 0..<150 where s.isRunning { try await Task.sleep(for: .milliseconds(100)) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(s.output.contains(expected), "\(id): \(s.status) \(s.output.prefix(300))")
        #expect(!s.isRunning)
    }

    @Test func stopKeepsSummary() async throws {
        let s = ToolSession()
        s.values["ping"] = ["host": "127.0.0.1", "count": "100"]
        s.run(tool("ping"))
        try await Task.sleep(for: .seconds(1.2))
        s.stop()
        try await Task.sleep(for: .milliseconds(500))
        #expect(!s.isRunning && s.output.contains("packet loss"))
    }
}

@Suite struct Reports {
    @Test func csvEscaping() {
        #expect(Report.csv([["a,b", "say \"x\"", "=1+1"]]) == "\"a,b\",\"say \"\"x\"\"\",'=1+1\n")
    }

    /// Collects for real into a throwaway store, exports, and checks that nothing identifying is left when redacted.
    @Test func exportIsCompleteAndRedacted() async throws {
        let m = try Monitor(storage: FileManager.default.temporaryDirectory.appending(path: "bv-\(UUID().uuidString)/t.sqlite"))
        m.start()
        try await Task.sleep(for: .seconds(7))
        #expect(m.system?.cpu != nil && !m.interfaces.isEmpty && !m.rates.isEmpty)
        let open = await Report.build(m, hours: 1, redact: false), closed = await Report.build(m, hours: 1, redact: true)
        await m.shutdown()
        #expect(Set(open.keys) == ["report.md", "events.csv", "metrics.csv", "routes.csv", "resolvers.csv"])
        #expect(open["metrics.csv"]!.contains("cpu.total") && open["report.md"]!.contains("## Wi-Fi"))
        let all = closed.values.joined()
        #expect(open["report.md"]!.contains("## Health checks") && open["report.md"]!.contains("## Hardware"))
        #expect(!closed["report.md"]!.contains("## Bluetooth"))
        for r in m.systemInfo.flatMap(\.rows) where r.isPrivate && r.value.count > 5 { #expect(!open["report.md"]!.contains(r.value), "\(r.label) was exported") }
        for secret in [m.vpn.portal, m.vpn.assignedIP, m.primary.router, NSUserName()].compactMap({ $0 }) + m.vpn.dnsServers + m.vpn.searchDomains {
            #expect(!all.localizedCaseInsensitiveContains(secret), "a private value survived redaction")
        }
    }
}

@Suite struct Lifecycle {
    /// Sampling must stop while paused or asleep, stay stopped when a paused Mac wakes, and restart otherwise.
    @Test func pauseAndSleep() async throws {
        let m = try Monitor(storage: FileManager.default.temporaryDirectory.appending(path: "bv-\(UUID().uuidString)/t.sqlite"))
        let center = NSWorkspace.shared.notificationCenter
        func moves(_ wait: Double = 4) async throws -> Bool {
            try await Task.sleep(for: .seconds(1))
            let before = m.system?.date
            try await Task.sleep(for: .seconds(wait))
            return m.system?.date != before
        }
        m.start()
        #expect(try await moves())
        m.togglePause()
        #expect(try await !moves())
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(try await !moves(6), "waking resumed a paused monitor")
        m.togglePause()
        #expect(try await moves())
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        #expect(try await !moves())
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(try await moves(8))
        await m.shutdown()
    }
}
