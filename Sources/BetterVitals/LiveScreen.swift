import SwiftUI
import VitalsCore

extension Monitor {
    var primaryName: String { primary.interface ?? "—" }
    var physicalDisk: DiskIO? { system?.disks.first { !$0.isVirtual } }
    func reading(_ d: Date?, _ v: String?, _ why: String = "Not reported") -> Reading<String> {
        guard let v else { return .unavailable(why) }
        return .value(v, at: d ?? .distantFuture)
    }
    func targetSeries() -> [ChartSeries] {
        let on = prefs.targets.filter(\.enabled)
        return on.enumerated().map { ChartSeries(key: $1.seriesKey, name: $1.name, color: Theme.series[$0 % Theme.series.count], maxGap: prefs.probeInterval * 5) }
    }
    func trafficSeries(_ name: String) -> [ChartSeries] {
        let g = prefs.interfaceInterval * 5
        return [ChartSeries(key: "if.\(name).rx", name: "Receive", color: Theme.cyan, fill: true, maxGap: g),
                ChartSeries(key: "if.\(name).tx", name: "Transmit", color: Theme.slate, maxGap: g)]
    }
}

struct LiveScreen: View {
    var scope: ChartScope
    @Environment(Monitor.self) private var monitor
    @Environment(Navigator.self) private var nav

    var body: some View {
        let m = monitor
        HStack(spacing: 0) {
            Page(title: "Live", subtitle: "\(Machine.chip) · up \(Machine.bootTime.map { Fmt.duration(Date.now.timeIntervalSince($0)) } ?? "—")") {
                RangePicker(scope: scope)
            } content: {
                Block("Network path", note: "Drawn from the routing table and live probes", first: true) { PathDiagram() }
                Block("Latency") {
                    TimeChart(series: m.targetSeries(), scope: scope, minimumTop: 20, height: 104, format: Fmt.ms)
                }
                Block("Throughput", note: m.primary.interface) {
                    TimeChart(series: m.trafficSeries(m.primaryName), scope: scope, minimumTop: 1e5, height: 92, format: Fmt.bps)
                }
                Block("CPU and memory") {
                    TimeChart(series: [.init(key: "cpu.total", name: "CPU", color: Theme.blue, fill: true)], scope: scope, domain: 0...100, height: 64, format: Fmt.pct, showsTime: false)
                    TimeChart(series: [.init(key: "mem.used", name: "Memory used", color: Theme.violet, fill: true), .init(key: "mem.swap", name: "Swap", color: Theme.slate)],
                              scope: scope, minimumTop: Double(ProcessInfo.processInfo.physicalMemory), unit: 1_073_741_824, height: 64) { Fmt.bytes(UInt64(max(0, $0))) }
                }
                Block("Latest events", trailing: { Button("Open timeline") { nav.screen = .events }.buttonStyle(.link).font(Theme.small) }) {
                    EventRows(events: Array(m.recentEvents.prefix(8)))
                }
            }
            .loadsHistory(m.targetSeries().map(\.key) + m.trafficSeries(m.primaryName).map(\.key) + ["cpu.total", "mem.used", "mem.swap"], scope)
            inspector
        }
    }

    private var inspector: some View {
        let m = monitor, w = m.wifi.value, s = m.system, r = m.rates[m.primaryName]
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Button { Task { await Report.export(m) } } label: { Label("Export diagnostic report…", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity) }
                    .controlSize(.large).padding(.top, 14)
                group("Wi-Fi", .wifi, m.lanes[.wifi] == .inactive ? "Off" : w?.associated == true ? "Connected" : "Not connected") {
                    KV("SSID", m.ssidReading)
                    KV("Signal", m.wifi.map { "\($0.rssi) dBm" })
                    KV("SNR", m.wifi.map { $0.snr.map { "\($0) dB" } ?? "—" })
                    KV("Channel", m.wifi.map { "\($0.channel) (\($0.band), \($0.width))" })
                }
                group("GlobalProtect", .vpn, m.vpn.connected ? "Connected" : m.vpn.installed ? "Not connected" : "Not installed") {
                    KV("Tunnel", m.reading(nil, m.vpn.tunnelInterface, "No tunnel interface"))
                    KV("Assigned IP", m.reading(nil, m.vpn.assignedIP, "No tunnel address"))
                    KV("Session", m.reading(nil, m.vpn.connected ? m.session.connectedAt.map { Fmt.duration(m.clock - $0.timeIntervalSince1970) } : nil, "Not connected"))
                }
                group("Traffic", nil, m.primaryName) {
                    KV("Receive", m.reading(r?.date, r.map { Fmt.bps($0.rx) }))
                    KV("Transmit", m.reading(r?.date, r.map { Fmt.bps($0.tx) }))
                }
                group("CPU", .cpu, s?.cpu.map { Fmt.pct($0.total) } ?? "—") {
                    KV("User / system", m.reading(s?.date, s?.cpu.map { "\(Fmt.pct($0.user)) / \(Fmt.pct($0.system))" }))
                    KV("Load average", m.reading(s?.date, s?.cpu.map { $0.load.map { String(format: "%.2f", $0) }.joined(separator: "  ") }))
                    KV("GPU", m.reading(s?.date, s?.gpu.map(Fmt.pct), "The GPU driver reports no utilization"))
                    KV("Thermal", m.reading(s?.date, s?.thermal.title))
                }
                group("Memory", .memory, s?.memory.map { $0.pressure.title } ?? "—") {
                    KV("Used", m.reading(s?.date, s?.memory.map { "\(Fmt.bytes($0.used)) of \(Fmt.bytes($0.total))" }))
                    KV("Swap", m.reading(s?.date, s?.memory.map { Fmt.bytes($0.swapUsed) }))
                }
                group("Disk", .disk, m.physicalDisk?.id ?? "—") {
                    KV("Read", m.reading(s?.date, m.physicalDisk.map { Fmt.rate($0.readRate) }))
                    KV("Write", m.reading(s?.date, m.physicalDisk.map { Fmt.rate($0.writeRate) }))
                    KV("Available", m.reading(nil, m.volumes.first { $0.path == "/" }.map { Fmt.disk($0.available) }))
                }
            }
            .padding(.horizontal, 16).padding(.bottom, 16)
        }
        .foregroundStyle(Theme.text).inspectorColumn()
    }

    private func group(_ t: String, _ lane: Lane?, _ status: String, @ViewBuilder _ c: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack {
                Text(t).font(Theme.section)
                Spacer()
                if let lane { StateLabel(state: monitor.lanes[lane] ?? .noData, text: status) } else { Text(status).font(Theme.body).foregroundStyle(Theme.text2) }
            }
            .padding(.bottom, 3)
            c()
            Divider().overlay(Theme.line).padding(.top, 9)
        }
        .padding(.top, 11)
    }
}

extension MemoryUsage.Pressure { var title: String { switch self { case .normal: "Normal pressure"; case .warning: "Pressure: warning"; case .critical: "Pressure: critical" } } }

struct EventRows: View {
    var events: [NetEvent]
    var body: some View {
        if events.isEmpty { Text("No events recorded yet").font(Theme.body).foregroundStyle(Theme.text3).padding(.vertical, 6) }
        VStack(spacing: 0) {
            ForEach(events) { e in
                HStack(spacing: 10) {
                    Image(systemName: e.state.symbol).foregroundStyle(e.state.color).frame(width: 16).accessibilityLabel(e.state.title)
                    Text(Fmt.stamp(e.date)).foregroundStyle(Theme.text2).frame(width: 104, alignment: .leading)
                    Text(e.category.title).foregroundStyle(Theme.text2).frame(width: 88, alignment: .leading)
                    Text(e.title).frame(width: 210, alignment: .leading)
                    Text(e.detail).foregroundStyle(Theme.text2).truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .font(Theme.num).lineLimit(1).frame(height: 23)
                Divider().overlay(Theme.grid)
            }
        }
    }
}

/// The path this Mac actually uses, with each hop's own probe result.
struct PathDiagram: View {
    @Environment(Monitor.self) private var monitor

    private struct Node { var symbol: String, title: String, line1: String, line2: String, state: LaneState }

    var body: some View {
        let m = monitor, w = m.wifi.value
        let iface = m.interfaces.first { $0.name == m.primary.interface }
        func target(_ role: ProbeTarget.Role) -> (ProbeTarget, TargetStatus)? {
            m.prefs.targets.first { $0.role == role && $0.enabled }.map { ($0, m.targets[$0.id] ?? .init()) }
        }
        func node(_ role: ProbeTarget.Role, _ symbol: String, _ fallback: String) -> Node {
            guard let (t, s) = target(role) else { return Node(symbol: symbol, title: fallback, line1: "Not probed", line2: "", state: .noData) }
            let st: LaneState = m.isPaused || s.date == nil && s.idle == nil ? .noData : s.idle != nil ? .inactive : s.isDown ? .failed : s.failure != nil ? .degraded : .ok
            return Node(symbol: symbol, title: t.name, line1: s.address ?? s.idle ?? "Waiting", line2: s.milliseconds.map(Fmt.ms) ?? s.failure ?? "", state: st)
        }
        let mac = Node(symbol: "laptopcomputer", title: "This Mac", line1: iface?.ipv4.first ?? "No IPv4 address",
                       line2: iface.map { "\($0.displayName) (\($0.name))" } ?? "No primary interface", state: m.isPaused ? .noData : iface?.isActive == true ? .ok : .failed)
        let vpn = Node(symbol: "checkmark.shield", title: "GlobalProtect", line1: m.vpn.assignedIP ?? "No tunnel address",
                       line2: m.vpn.tunnelInterface ?? (m.vpn.installed ? "Not connected" : "Not installed"), state: m.vpn.connected ? .ok : m.lanes[.vpn] == .failed ? .failed : .inactive)
        let gw = node(.gateway, "wifi.router", "Gateway"), net = node(.internet, "globe", "Internet"), corp = node(.vpn, "building.2", "VPN target")
        return HStack(spacing: 0) {
            view(mac)
            link(gw.state, label: w?.associated == true && w?.interface == m.primary.interface ? "\(w!.rssi) dBm" : "")
            view(gw)
            Fork(top: net.state, bottom: vpn.state).frame(width: 64, height: 112)
            VStack(alignment: .leading, spacing: 20) {
                view(net)
                HStack(spacing: 0) { view(vpn); link(corp.state, label: ""); view(corp) }
            }
        }
        .frame(height: 124)
    }

    private func view(_ n: Node) -> some View {
        HStack(spacing: 10) {
            Image(systemName: n.symbol).font(.system(size: 21, weight: .light)).foregroundStyle(Theme.text2).frame(width: 30)
                .overlay(alignment: .topTrailing) { Dot(color: n.state.color).offset(x: 4, y: -4) }
            VStack(alignment: .leading, spacing: 1) {
                Text(n.title).font(.system(size: 12, weight: .medium))
                Text(n.line1).font(Theme.smallNum).foregroundStyle(Theme.text2)
                Text(n.line2.isEmpty ? " " : n.line2).font(Theme.smallNum).foregroundStyle(n.state == .failed || n.state == .degraded ? n.state.color : Theme.text2)
            }
            .lineLimit(1)
        }
        .fixedSize().accessibilityElement(children: .combine).accessibilityValue(n.state.title)
    }

    private func link(_ s: LaneState, label: String) -> some View {
        Rectangle().fill(s == .ok ? Theme.text3 : s.color).frame(height: 1).frame(minWidth: 24, maxWidth: 110)
            .overlay(alignment: .top) { Text(label).font(Theme.smallNum).foregroundStyle(Theme.text3).fixedSize().offset(y: -16) }.padding(.horizontal, 12)
    }

    private struct Fork: View {
        var top: LaneState, bottom: LaneState
        var body: some View {
            Canvas { c, s in
                for (st, y) in [(top, 24.0), (bottom, s.height - 24)] {
                    let p = Path { $0.move(to: .init(x: 8, y: s.height / 2)); $0.addCurve(to: .init(x: s.width - 10, y: y), control1: .init(x: s.width * 0.6, y: s.height / 2), control2: .init(x: s.width * 0.3, y: y)) }
                    c.stroke(p, with: .color(st == .ok ? Theme.text3 : st.color), lineWidth: 1)
                }
            }
        }
    }
}
