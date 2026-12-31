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
                    HStack(alignment: .top, spacing: 0) {
                        scanTable
                        ChannelChart(networks: m.networks, current: on ? w?.channel : nil).frame(width: 300).padding(.leading, 18)
                    }
                    .frame(maxHeight: .infinity)
                }
                .padding(.horizontal, 20)
                association(w)
            }
        }
        .loadsHistory(["wifi.rssi", "wifi.noise", "wifi.tx"], scope)
        .task { await m.refreshMCS() }
        .task { if m.networks.isEmpty { await m.scan() } }
    }

    private var scanTable: some View {
        let m = monitor
        return Block("Nearby networks", note: m.scanDate.map { "\(m.networks.count) radios · scanned \(Fmt.stamp($0))" }) {
            Button(m.isScanning ? "Scanning…" : "Scan now") { Task { await m.scan() } }.controlSize(.small).disabled(m.isScanning)
        } content: {
            if let e = m.scanError { Note(text: "Scan failed: \(e)", symbol: "exclamationmark.triangle") }
            Table(m.networks.sorted(using: sort), sortOrder: $sort) {
                TableColumn("SSID") { n in
                    if let s = n.ssid { Text(s.orDash) } else { Text(m.needsLocation ? "Restricted" : "Hidden network").foregroundStyle(Theme.text3) }
                }
                TableColumn("BSSID") { n in Text(n.bssid.map(m.shown) ?? (m.needsLocation ? "Restricted" : "—")).foregroundStyle(n.bssid == nil ? Theme.text3 : Theme.text) }
                TableColumn("RSSI", value: \.rssi) { Text("\($0.rssi) dBm") }.width(64)
                TableColumn("Channel", value: \.channel) { Text("\($0.channel)") }.width(54)
                TableColumn("Band", value: \.band).width(56)
                TableColumn("Width", value: \.width).width(56)
                TableColumn("Security", value: \.security)
            }
            .dataTable()
        }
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

/// Radios seen per channel. The current channel is highlighted.
struct ChannelChart: View {
    var networks: [ScannedNetwork], current: Int?
    var body: some View {
        let bands = ["2.4 GHz", "5 GHz", "6 GHz"].compactMap { b -> (String, [(Int, Int)])? in
            let c = Dictionary(grouping: networks.filter { $0.band == b }, by: \.channel).mapValues(\.count).sorted { $0.key < $1.key }
            return c.isEmpty ? nil : (b, c.map { ($0.key, $0.value) })
        }
        let top = max(1, bands.flatMap { $0.1.map(\.1) }.max() ?? 1)
        Block("Radios by channel", note: "From the last scan") {
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(bands, id: \.0) { b in
                        Text(b.0).font(Theme.small).foregroundStyle(Theme.text3).padding(.top, 4)
                        ForEach(b.1, id: \.0) { ch, n in
                            HStack(spacing: 8) {
                                Text("\(ch)").frame(width: 30, alignment: .trailing).foregroundStyle(ch == current ? Theme.text : Theme.text2)
                                GeometryReader { g in Rectangle().fill(ch == current ? Theme.cyan : Theme.blue.opacity(0.55)).frame(width: max(2, g.size.width * Double(n) / Double(top))) }.frame(height: 9)
                                Text("\(n)").frame(width: 20, alignment: .leading)
                            }
                            .font(Theme.smallNum).frame(height: 15)
                            .accessibilityElement(children: .ignore).accessibilityLabel("Channel \(ch): \(n) radios")
                        }
                    }
                }
            }
        }
    }
}
