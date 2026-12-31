import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VitalsCore

/// Writes a folder a colleague can read without BetterVitals: a Markdown summary plus CSV files.
enum Report {
    static func csv(_ rows: [[String]]) -> String {
        rows.map { $0.map { f in
            // A leading =, + or @ would be run as a formula by spreadsheet apps.
            let s = ["=", "+", "@"].contains(where: f.hasPrefix) ? "'" + f : f
            return s.contains(where: { ",\"\n".contains($0) }) ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
        }.joined(separator: ",") }.joined(separator: "\n") + "\n"
    }

    private static func iso(_ d: Date) -> String { d.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true)) }

    static func eventRows(_ e: [NetEvent]) -> [[String]] {
        [["time_utc", "category", "state", "interface", "event", "detail", "source"]] + e.map { [iso($0.date), $0.category.title, $0.state.title, $0.interface, $0.title, $0.detail, $0.source] }
    }

    static func exportEvents(_ e: [NetEvent]) {
        let p = NSSavePanel()
        p.allowedContentTypes = [.commaSeparatedText]
        p.nameFieldStringValue = "bettervitals-events.csv"
        if p.runModal() == .OK, let u = p.url { write { try csv(eventRows(e)).write(to: u, atomically: true, encoding: .utf8) } }
    }

    private static func write(_ f: () throws -> Void) { do { try f() } catch { NSAlert(error: error).runModal() } }

    @Observable final class Options { var hours = 1.0; var redact = true }

    private struct Accessory: View {
        @Bindable var o: Options
        var body: some View {
            HStack(spacing: 16) {
                Picker("Include", selection: $o.hours) { Text("Last hour").tag(1.0); Text("Last 6 hours").tag(6.0); Text("Last 24 hours").tag(24.0); Text("Last 7 days").tag(168.0) }.fixedSize()
                Toggle("Redact names and addresses", isOn: $o.redact)
            }.padding(12)
        }
    }

    static func export(_ m: Monitor) async {
        let o = Options(), p = NSSavePanel()
        p.title = "Export Diagnostic Report"
        p.nameFieldStringValue = "BetterVitals \(Date.now.formatted(.iso8601.year().month().day())) \(Fmt.hm.string(from: .now).replacingOccurrences(of: ":", with: ""))"
        p.accessoryView = NSHostingView(rootView: Accessory(o: o))
        p.accessoryView?.frame.size = p.accessoryView?.fittingSize ?? .zero
        guard p.runModal() == .OK, let u = p.url else { return }
        let files = await build(m, hours: o.hours, redact: o.redact)
        write {
            try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
            for (n, t) in files { try t.write(to: u.appending(path: n), atomically: true, encoding: .utf8) }
            NSWorkspace.shared.activateFileViewerSelecting([u])
        }
    }

    static func build(_ m: Monitor, hours: Double, redact: Bool) async -> [String: String] {
        let end = Date.now.timeIntervalSince1970, start = end - hours * 3600
        let events = await m.store.events(from: start, to: end), incidents = Correlator.incidents(events)
        var metrics = [["time_utc", "metric", "min", "average", "max", "lost"]]
        for k in await m.store.seriesKeys() {
            for s in await m.store.history(k, from: start, to: end, maxPoints: Int(min(3600, hours * 360))) {
                let f = { (v: Double) in v.isNaN ? "" : String(format: "%.3f", v) }
                metrics.append([iso(Date(timeIntervalSince1970: s.t)), k, f(s.lo), f(s.v), f(s.hi), s.isLost ? "1" : "0"])
            }
        }
        let w = m.wifi.value, v = m.vpn, c = m.system
        var t = "# BetterVitals diagnostic report\n\nCreated \(iso(.now)). Covers the last \(Fmt.duration(hours * 3600)).\(redact ? " Names and addresses are redacted." : "")\n"
        func section(_ n: String, _ rows: [(String, String?)]) { t += "\n## \(n)\n\n| | |\n|---|---|\n" + rows.map { "| \($0.0) | \(($0.1 ?? "Unavailable").replacingOccurrences(of: "|", with: "\\|")) |" }.joined(separator: "\n") + "\n" }
        section("System", [("macOS", ProcessInfo.processInfo.operatingSystemVersionString), ("Chip", Machine.chip), ("CPU", c?.cpu.map { "\(Fmt.pct($0.total)), load \($0.load.map { String(format: "%.2f", $0) }.joined(separator: " "))" }),
            ("Memory", c?.memory.map { "\(Fmt.bytes($0.used)) of \(Fmt.bytes($0.total)), swap \(Fmt.bytes($0.swapUsed)), \($0.pressure.title.lowercased())" }), ("Thermal state", c?.thermal.title),
            ("Disk", m.physicalDisk.map { "\($0.model), read \(Fmt.rate($0.readRate)), write \(Fmt.rate($0.writeRate)), \($0.errors) errors" }), ("Disk space", m.volumes.first { $0.path == "/" }.map { "\(Fmt.disk($0.available)) of \(Fmt.disk($0.total)) available" })])
        section("Wi-Fi", [("SSID", w?.ssid ?? (m.needsLocation ? "Restricted: Location permission not granted" : nil)), ("BSSID", w?.bssid ?? (m.needsLocation ? "Restricted: Location permission not granted" : nil)), ("RSSI / noise / SNR", w.map { "\($0.rssi) / \($0.noise) dBm / \($0.snr.map { "\($0) dB" } ?? "—")" }),
            ("Channel", w.map { "\($0.channel), \($0.band), \($0.width)" }), ("PHY", w?.phy), ("Security", w?.security), ("Transmit rate", w.map { "\(Int($0.txRate)) Mbps" })])
        if w?.associated == true { section("Wi-Fi checks", m.wifiFindings.map { ($0.title, "\($0.state == .noData ? "" : $0.state.title + ": ")\($0.value). \($0.detail)") }) }
        if !m.networks.isEmpty {
            t += "\n## Nearby networks\n\n| SSID | BSSID | RSSI | Channel | Band | Width | Standard | Security |\n|---|---|---|---|---|---|---|---|\n"
            t += m.networks.map { "| \(($0.ssid ?? "—").replacingOccurrences(of: "|", with: "\\|")) | \($0.bssid ?? "—") | \($0.rssi) dBm | \($0.channel) | \($0.band) | \($0.width) | \($0.phy) | \($0.security) |" }.joined(separator: "\n") + "\n"
        }
        section("GlobalProtect", [("Client", v.clientVersion ?? "Not installed"), ("Connected", v.connected ? "Yes" : "No"), ("Portal", v.portal), ("Gateway", m.session.gateway), ("Tunnel", v.tunnelInterface), ("Assigned IP", v.assignedIP), ("Connected at", m.session.connectedAt.map(iso)), ("DNS", v.dnsServers.joined(separator: ", "))])
        if m.systemInfoDate == nil { await m.loadSystemInfo() }
        section("Health checks", m.healthFindings.map { ($0.title, "\($0.state.title): \($0.value). \($0.detail)") })
        if let i = m.interfaces.first(where: { $0.name == m.primary.interface }) {
            await m.refreshDetail(i.name)
            section("Interface \(i.name)", m.interfaceFindings(i).map { ($0.title, "\($0.state.title): \($0.value). \($0.detail)") })
        }
        // Private rows never leave the app. Device names such as "Sam's iPhone" are left out of redacted reports.
        for s in m.systemInfo where !(redact && s.namesDevices) { section(s.title, s.rows.filter { !$0.isPrivate }.map { (String(repeating: "– ", count: $0.indent) + $0.label, $0.value) }) }
        section("Connectivity", m.prefs.targets.filter(\.enabled).map { x in
            let s = m.stats(x, window: min(3600, hours * 3600))
            return ("\(x.name) \(m.targets[x.id]?.address ?? "")", s.sent == 0 ? m.targets[x.id]?.idle : "average \(s.average.map(Fmt.ms) ?? "—"), p95 \(s.p95.map(Fmt.ms) ?? "—"), jitter \(s.jitter.map(Fmt.ms) ?? "—"), loss \(String(format: "%.2f", s.lossPercent ?? 0))% of \(s.sent) (up to the last hour)")
        })
        t += "\n## Incidents\n"
        if incidents.isEmpty { t += "\nNo warnings or failures were recorded.\n" }
        for i in incidents {
            t += "\n### \(iso(i.start)): \(i.title)\n\nObserved:\n\n" + i.events.map { "- \(Fmt.dayClock.string(from: $0.date)) \($0.category.title): \($0.title). \($0.detail) (\($0.source))" }.joined(separator: "\n") + "\n"
            if !i.inferences.isEmpty { t += "\nInferred, not measured:\n\n" + i.inferences.map { "- \($0.statement). \($0.basis)" }.joined(separator: "\n") + "\n" }
        }
        let routes = csv([["destination", "gateway", "interface", "flags", "family", "scoped"]] + m.routes.map { [$0.destination, $0.gateway, $0.interface, $0.flags, $0.isIPv6 ? "IPv6" : "IPv4", "\($0.isScoped)"] })
        let resolvers = csv([["scope", "servers", "domain", "search", "interface"]] + m.resolvers.map { [$0.isScoped ? "scoped" : "default", $0.servers.joined(separator: " "), $0.domain, $0.searchDomains.joined(separator: " "), $0.interface] })
        var files = ["report.md": t, "events.csv": csv(eventRows(events)), "metrics.csv": csv(metrics), "routes.csv": routes, "resolvers.csv": resolvers]
        if redact {
            var secrets = [w?.ssid, v.portal, m.session.gateway, m.session.portal, NSUserName(), NSFullUserName(), Host.current().localizedName].compactMap { $0 } + v.searchDomains + m.networks.compactMap(\.ssid)
            // The parent domain of the portal identifies the organization just as well.
            if let d = v.portal?.split(separator: ".").suffix(2), d.count == 2 { secrets.append(d.joined(separator: ".")) }
            // Networks joined earlier are named in event details, and custom targets may be internal host names.
            secrets += events.filter { $0.kind == .wifiAssociated }.compactMap { $0.detail.components(separatedBy: ", channel").first }
            secrets += m.prefs.targets.map(\.host).filter { $0.contains(where: \.isLetter) }
            let s = secrets, plain = files
            files = await Prober.offload { plain.mapValues { Redactor.redact($0, secrets: s) } }
        }
        return files
    }
}
