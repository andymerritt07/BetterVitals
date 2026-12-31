import SwiftUI
import VitalsCore

extension Monitor {
    var needsLocation: Bool { locationStatus != .authorizedAlways }
    private func gated(_ get: (WiFiSnapshot) -> String?) -> Reading<String> {
        switch wifi {
        case .value(let w, let d):
            if let v = get(w) { return .value(v, at: d) }
            if !w.associated { return .unavailable("Not associated") }
            return needsLocation ? .restricted("macOS hides network names and BSSIDs until Location access is granted") : .unavailable("Not reported by CoreWLAN")
        default: return wifi.map { _ in "" }
        }
    }
    var ssidReading: Reading<String> { gated(\.ssid) }
    var bssidReading: Reading<String> { gated { [self] in $0.bssid.map(shown) } }
    func shown(_ b: String) -> String {
        guard prefs.maskBSSID else { return b }
        let p = b.split(separator: ":")
        return p.count == 6 ? "\(p[0]):··:··:··:··:\(p[5])" : b
    }
}

struct WiFiScreen: View {
    var scope: ChartScope
    @Environment(Monitor.self) private var monitor
    @AppStorage("wifi.tab") private var tab = 0
    @State private var bandChoice: String?
    @State private var sort = [KeyPathComparator(\ScannedNetwork.rssi, order: .reverse)]

    var body: some View {
        let m = monitor, w = m.wifi.value, on = w?.associated == true
        Page(title: "Wi-Fi", subtitle: w.map { "\($0.interface) · " + (on ? "\($0.band) channel \($0.channel), \($0.width)" : $0.powerOn ? "not associated" : "off") } ?? "No Wi-Fi interface", scrolls: false) {
            RangePicker(scope: scope)
        } content: {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    StatStrip(items: [
                        .init("RSSI", on ? "\(w!.rssi) dBm" : nil, note: on && Double(w!.rssi) < m.prefs.rssiLow ? "Below \(Int(m.prefs.rssiLow)) dBm limit" : ""),
                        .init("Noise", on && w!.noise != 0 ? "\(w!.noise) dBm" : nil),
                        .init("SNR", on ? w!.snr.map { "\($0) dB" } : nil),
                        .init("Transmit rate", on ? "\(Int(w!.txRate)) Mbps" : nil, note: "PHY rate, not throughput"),
                    ])
                    TimeChart(series: [.init(key: "wifi.rssi", name: "RSSI", color: Theme.blue), .init(key: "wifi.noise", name: "Noise", color: Theme.slate)],
                              scope: scope, domain: -100 ... -20, height: 150, format: { "\(Int($0.rounded())) dBm" }, reference: (m.prefs.rssiLow, "\(Int(m.prefs.rssiLow)) dBm low-signal limit"), showsTime: false)
                    TimeChart(series: [.init(key: "wifi.tx", name: "Transmit rate", color: Theme.cyan)], scope: scope, minimumTop: 100, height: 52, format: { "\(Int($0.rounded())) Mbps" })
                        .padding(.top, 6)
                    HStack(spacing: 10) {
                        Picker("", selection: $tab) { Text("Diagnostics").tag(0); Text("Channels").tag(1); Text("Nearby networks").tag(2) }
                            .pickerStyle(.segmented).labelsHidden().fixedSize()
                        if tab == 1 {
                            Picker("Band", selection: Binding(get: { band }, set: { bandChoice = $0 })) { ForEach(["2.4 GHz", "5 GHz", "6 GHz"], id: \.self) { Text($0) } }.fixedSize()
                        }
                        Spacer()
                        if let e = m.scanError { Note(text: "Scan failed: \(e)", symbol: "exclamationmark.triangle") }
                        else if let d = m.scanDate { Text("\(m.networks.count) networks, scanned \(Fmt.stamp(d))").font(Theme.small).foregroundStyle(Theme.text3).lineLimit(1) }
                        Button(m.isScanning ? "Scanning…" : "Scan now") { Task { await m.scan() } }.disabled(m.isScanning)
                    }
                    .controlSize(.small).frame(height: 40)
                    Group {
                        switch tab {
                        case 0: findings
                        case 1: ChannelView(networks: m.networks, link: w, band: band, scanning: m.isScanning)
                        default: scanTable
                        }
                    }
                    .frame(maxHeight: .infinity, alignment: .top)
                }
                .padding(.horizontal, 20)
                association(w)
            }
        }
        .loadsHistory(["wifi.rssi", "wifi.noise", "wifi.tx"], scope)
        .task { m.requestLocationIfUndecided(); await m.refreshMCS() }
        .task { if m.networks.isEmpty { await m.scan() } }
    }

    private var band: String { bandChoice ?? monitor.wifi.value.flatMap { $0.associated ? $0.band : nil } ?? "5 GHz" }

    private var findings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(monitor.wifiFindings) { f in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Dot(color: f.state == .noData ? Theme.text3 : f.state.color)
                        Text(f.title).frame(width: 128, alignment: .leading)
                        Text(f.value).frame(width: 176, alignment: .leading).foregroundStyle(f.state == .degraded || f.state == .failed ? f.state.color : Theme.text)
                        Text(f.detail).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .font(Theme.num).padding(.vertical, 6)
                    .accessibilityElement(children: .combine).accessibilityValue(f.state.title)
                    Divider().overlay(Theme.line)
                }
                Note(text: "Values are measured. Causes are inferred from them. Delay and rate cover the last 15 minutes.").padding(.vertical, 10)
                Button("Open Apple Wireless Diagnostics") { NSWorkspace.shared.open(URL(filePath: "/System/Library/CoreServices/Applications/Wireless Diagnostics.app")) }.controlSize(.small).padding(.bottom, 14)
            }
        }
    }

    private var scanTable: some View {
        let m = monitor
        let noNames = m.networks.allSatisfy { $0.ssid == nil }
        return Table(m.networks.sorted(using: sort), sortOrder: $sort) {
            TableColumn("SSID") { n in
                if let s = n.ssid, !s.isEmpty { HStack(spacing: 5) { Text(s); if n.bssid != nil, n.bssid == m.wifi.value?.bssid { Text("connected").font(Theme.small).foregroundStyle(Theme.cyan) } } }
                else { Text(m.needsLocation ? "Restricted" : noNames ? "Name withheld by macOS" : "Hidden network").foregroundStyle(Theme.text3) }
            }.width(min: 110, ideal: 170)
            TableColumn("BSSID") { n in Text(n.bssid.map(m.shown) ?? (m.needsLocation ? "Restricted" : "—")).foregroundStyle(n.bssid == nil ? Theme.text3 : Theme.text) }.width(min: 80, ideal: 118)
            TableColumn("RSSI", value: \.rssi) { Text("\($0.rssi) dBm") }.width(60)
            TableColumn("Channel", value: \.channel) { Text("\($0.channel)") }.width(54)
            TableColumn("Band", value: \.band).width(52)
            TableColumn("Width", value: \.width).width(54)
            TableColumn("Standard", value: \.phy).width(58)
            TableColumn("Airtime", value: \.utilization) { n in Text(n.beacon.utilization.map { "\(Int($0.rounded()))%" } ?? "—").foregroundStyle(n.beacon.utilization == nil ? Theme.text3 : Theme.text) }.width(50)
            TableColumn("Clients", value: \.clients) { n in Text(n.beacon.clients.map(String.init) ?? "—").foregroundStyle(n.beacon.clients == nil ? Theme.text3 : Theme.text) }.width(46)
            TableColumn("Security", value: \.security)
        }
        .dataTable()
    }

    private func association(_ w: WiFiSnapshot?) -> some View {
        let m = monitor
        let root = "Only available to root through wdutil; no public API reports it"
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Association").font(Theme.section).padding(.vertical, 12)
                KV("SSID", m.ssidReading)
                KV("BSSID", m.bssidReading)
                if m.needsLocation {
                    VStack(alignment: .leading, spacing: 8) {
                        Note(text: "macOS treats network names and BSSIDs as location data. Roam addresses need this too.", symbol: "lock")
                        Button("Allow network names…") { m.requestLocation() }.controlSize(.small)
                    }
                    .padding(.vertical, 8)
                }
                rule
                KV("Band", m.wifi.map(\.band)); KV("Channel", m.wifi.map { "\($0.channel)" }); KV("Channel width", m.wifi.map(\.width))
                KV("PHY", m.wifi.map(\.phy)); KV("Security", m.wifi.map(\.security)); KV("Country", m.wifi.map { $0.country ?? "—" })
                rule
                KV("Transmit rate", m.wifi.map { "\(Int($0.txRate)) Mbps" })
                KV("MCS index", m.mcs.map { "\($0)" }, staleAfter: .infinity)
                KV("Receive rate", .unsupported(root)); KV("Spatial streams", .unsupported(root)); KV("Guard interval", .unsupported(root))
                Text("Wi-Fi events, last 24 hours").font(Theme.section).padding(.top, 18).padding(.bottom, 6)
                let ev = m.recentEvents.filter { $0.category == .wifi }.prefix(12)
                if ev.isEmpty { Text("None recorded").font(Theme.body).foregroundStyle(Theme.text3) }
                ForEach(ev) { e in
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) { Dot(color: e.state.color); Text(e.title); Spacer(); Text(Fmt.stamp(e.date)).foregroundStyle(Theme.text2) }
                        Text(e.detail).foregroundStyle(Theme.text2).lineLimit(2)
                    }
                    .font(Theme.smallNum).padding(.vertical, 4)
                }
            }
            .padding(.horizontal, 16).padding(.bottom, 16)
        }
        .inspectorColumn()
    }

    private var rule: some View { Divider().overlay(Theme.line).padding(.vertical, 7) }
}

/// Every access point heard on one band, drawn over the channels it occupies, with a comparison of the channel choices.
struct ChannelView: View {
    var networks: [ScannedNetwork], link: WiFiSnapshot?, band: String, scanning: Bool
    private struct Shape { var span: ClosedRange<Double>, rssi: Int, name: String, mine: Bool }

    private var shapes: [Shape] {
        Dictionary(grouping: networks.filter { $0.band == band }, by: \.radio).values.map { g in
            let top = g.max { $0.rssi < $1.rssi }!, own = g.first { $0.bssid != nil && $0.bssid == link?.bssid }
            let names = Set(g.compactMap(\.ssid).filter { !$0.isEmpty }), lead = own?.ssid ?? names.sorted().first ?? "Hidden"
            return Shape(span: g.map(\.span).max { $0.upperBound - $0.lowerBound < $1.upperBound - $1.lowerBound }!, rssi: top.rssi, name: lead + (names.count > 1 ? " +\(names.count - 1)" : ""), mine: own != nil)
        }.sorted { $0.mine != $1.mine ? !$0.mine : $0.rssi > $1.rssi }
    }
    private var domain: ClosedRange<Double> { band == "2.4 GHz" ? -2...16 : band == "5 GHz" ? 32...181 : -3...237 }
    private var ticks: [Int] { band == "2.4 GHz" ? Array(1...13) : band == "5 GHz" ? Array(stride(from: 36, through: 64, by: 4)) + Array(stride(from: 100, through: 144, by: 4)) + Array(stride(from: 149, through: 177, by: 4)) : Array(stride(from: 1, through: 233, by: 16)) }

    var body: some View {
        let width = link.flatMap { $0.associated && $0.band == band ? ChannelPlan.megahertz($0.width) : nil } ?? (band == "2.4 GHz" ? 20 : 80)
        let loads = ChannelAnalysis.loads(networks, band: band, width: width, current: link), best = ChannelAnalysis.quieter(loads)
        let s = shapes
        VStack(alignment: .leading, spacing: 10) {
            Canvas { g, size in draw(s, &g, size) }
                .frame(minHeight: 130, maxHeight: 230)
                .overlay { if s.isEmpty { Text(scanning ? "Scanning…" : "Nothing heard on \(band)").font(Theme.body).foregroundStyle(Theme.text3) } }
                .accessibilityLabel("Access points by channel on \(band)").accessibilityValue(s.map { "\($0.name) \($0.rssi) dBm" }.joined(separator: ", "))
            Table(loads) {
                TableColumn("Channels") { Text($0.label) }.width(80)
                TableColumn("Other access points") { Text("\($0.radios)") }.width(118)
                TableColumn("Strongest") { Text($0.strongest.map { "\($0) dBm" } ?? "—") }.width(70)
                TableColumn("Airtime in use") { Text($0.utilization.map { "\(Int($0.rounded()))%" } ?? "Not reported").foregroundStyle($0.utilization == nil ? Theme.text3 : Theme.text) }.width(90)
                TableColumn("Notes") { l in
                    HStack(spacing: 10) {
                        if l.isCurrent { Text("In use").foregroundStyle(Theme.cyan) }
                        if l == best { Text("Quieter from here").foregroundStyle(Theme.ok) }
                        if l.isDFS { Text("Shared with radar (DFS)").foregroundStyle(Theme.text3) }
                    }
                }
            }
            .dataTable()
            Note(text: "Compares \(width) MHz choices by what this Mac heard in the last scan. Access points are estimated by grouping similar BSSIDs. Non-Wi-Fi interference is not visible.").padding(.bottom, 10)
        }
    }

    private func draw(_ shapes: [Shape], _ g: inout GraphicsContext, _ size: CGSize) {
        let left = 58.0, bottom = size.height - 18, top = 6.0
        let x = { (c: Double) in left + (c - domain.lowerBound) / (domain.upperBound - domain.lowerBound) * (size.width - left) }
        let y = { (r: Double) in top + (-20 - max(-100, min(-20, r))) / 80 * (bottom - top) }
        for r in stride(from: -100.0, through: -20, by: 20) {
            g.stroke(Path { $0.move(to: .init(x: left, y: y(r))); $0.addLine(to: .init(x: size.width, y: y(r))) }, with: .color(Theme.grid), lineWidth: 1)
            g.draw(Text("\(Int(r)) dBm").font(Theme.smallNum).foregroundStyle(Theme.text3), at: .init(x: left - 8, y: max(8, y(r))), anchor: .trailing)
        }
        // The channel in use is always labelled; the rest are skipped where they would collide.
        let now = link?.band == band ? link?.channel : nil
        var taken: [Double] = []
        for t in ticks.filter({ $0 == now }) + ticks.filter({ $0 != now }) where !taken.contains(where: { abs($0 - x(Double(t))) < 25 }) {
            taken.append(x(Double(t)))
            g.draw(Text("\(t)").font(Theme.smallNum).foregroundStyle(t == now ? Theme.cyan : Theme.text3), at: .init(x: x(Double(t)), y: size.height - 7))
        }
        var used: [CGRect] = []
        let palette = [Theme.blue, Theme.violet, Theme.slate]
        for (n, s) in shapes.enumerated() {
            let a = x(s.span.lowerBound), b = x(s.span.upperBound), h = y(Double(s.rssi)), e = min(6, (b - a) * 0.15), c = s.mine ? Theme.cyan : palette[n % palette.count]
            let p = Path { p in
                p.move(to: .init(x: a, y: bottom)); p.addLine(to: .init(x: a + e, y: h)); p.addLine(to: .init(x: b - e, y: h)); p.addLine(to: .init(x: b, y: bottom))
            }
            g.fill(p, with: .color(c.opacity(s.mine ? 0.22 : 0.08))); g.stroke(p, with: .color(c.opacity(s.mine ? 1 : 0.75)), lineWidth: s.mine ? 2 : 1)
        }
        // The connected access point is last in drawing order but gets the first choice of label position.
        for s in shapes.reversed() {
            let t = g.resolve(Text(s.name).font(Theme.small).foregroundStyle(s.mine ? Theme.cyan : Theme.text2)), z = t.measure(in: size)
            let mid = min(max((x(s.span.lowerBound) + x(s.span.upperBound)) / 2, left + z.width / 2), size.width - z.width / 2), h = y(Double(s.rssi))
            for dy in [-8.0, 9, 23, 37] {
                let r = CGRect(x: mid - z.width / 2, y: h + dy - z.height / 2, width: z.width, height: z.height)
                if r.minY < 0 || r.maxY > bottom || used.contains(where: { $0.intersects(r) }) { continue }
                g.draw(t, in: r); used.append(r); break
            }
        }
    }
}
