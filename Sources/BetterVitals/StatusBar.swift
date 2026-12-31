import AppKit
import SwiftUI
import VitalsCore

/// Menu bar item, its popover, and the optional floating strip.
final class StatusController: NSObject {
    private let monitor: Monitor, history: HistoryCache, nav: Navigator
    private var item: NSStatusItem?
    private let popover = NSPopover()
    private var strip: NSPanel?
    private var shown = ""

    init(monitor: Monitor, history: HistoryCache, nav: Navigator) {
        self.monitor = monitor; self.history = history; self.nav = nav
        super.init()
        popover.behavior = .transient
        popover.appearance = NSAppearance(named: .darkAqua)
        monitor.onPreferencesChanged = { [weak self] in self?.apply() }
        apply()
        track()
    }

    private func apply() {
        if monitor.prefs.showMenuBar, item == nil {
            item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            item?.button?.target = self
            item?.button?.action = #selector(toggle)
            item?.button?.image = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: "BetterVitals")
            item?.button?.imagePosition = .imageLeading
        } else if !monitor.prefs.showMenuBar, let i = item { NSStatusBar.system.removeStatusItem(i); item = nil }
        shown = ""
        render()
        if monitor.prefs.showFloatingStrip, strip == nil { makeStrip() } else if !monitor.prefs.showFloatingStrip { strip?.close(); strip = nil }
    }

    /// Redraws only when a value it reads has changed.
    private func track() {
        withObservationTracking { render() } onChange: { [weak self] in
            Task { @MainActor in try? await Task.sleep(for: .milliseconds(400)); self?.track() }
        }
    }

    private func render() {
        let m = monitor, p = m.prefs
        guard let b = item?.button else { return }
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let out = NSMutableAttributedString()
        func add(_ s: String, _ c: NSColor = .labelColor) { out.append(NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: c])) }
        if m.isPaused { add(" Paused") } else {
            if p.menuBarNetwork {
                if let w = m.wifi.value, w.associated { add(" \(w.rssi) dBm") }
                if m.vpn.installed { add("  VPN "); add("●", m.vpn.connected ? NSColor(Theme.ok) : m.lanes[.vpn] == .failed ? NSColor(Theme.bad) : .tertiaryLabelColor) }
            }
            if p.menuBarThroughput, let r = m.rates[m.primaryName] { add("  ↓\(short(r.rx)) ↑\(short(r.tx))") }
            if p.menuBarSystem, let c = m.system?.cpu, let mem = m.system?.memory {
                add("  CPU \(Int(c.total.rounded()))%")
                add("  MEM \(Int((100 * Double(mem.used) / Double(mem.total)).rounded()))%", mem.pressure == .normal ? .labelColor : NSColor(mem.pressure == .warning ? Theme.warn : Theme.bad))
            }
        }
        guard out.string + "\(m.vpn.connected)" != shown else { return }
        shown = out.string + "\(m.vpn.connected)"
        b.attributedTitle = out
    }

    private func short(_ v: Double) -> String { v >= 1e6 ? String(format: "%.1fM", v / 1e6) : String(format: "%.0fk", v / 1e3) }

    @objc private func toggle() {
        guard let b = item?.button else { return }
        if popover.isShown { popover.performClose(nil); return }
        // Built on demand and dropped on close, so a closed popover costs nothing.
        popover.contentViewController = NSHostingController(rootView: PopoverView { [weak self] in self?.popover.performClose(nil) }
            .environment(monitor).environment(history).environment(nav))
        popover.delegate = self
        popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    private func makeStrip() {
        let p = NSPanel(contentRect: .init(x: 0, y: 0, width: 480, height: 36), styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isMovableByWindowBackground = true
        p.backgroundColor = .clear; p.isOpaque = false; p.hasShadow = true; p.isReleasedWhenClosed = false
        let h = NSHostingView(rootView: StripView().environment(monitor).environment(nav))
        p.contentView = h
        p.setContentSize(h.fittingSize)
        if !p.setFrameUsingName("strip"), let s = NSScreen.main { p.setFrameTopLeftPoint(.init(x: s.visibleFrame.minX + 40, y: s.visibleFrame.maxY - 20)) }
        p.setFrameAutosaveName("strip")
        p.orderFrontRegardless()
        strip = p
    }
}

extension StatusController: NSPopoverDelegate {
    func popoverDidClose(_ n: Notification) { popover.contentViewController = nil }
}

struct StripView: View {
    @Environment(Monitor.self) private var monitor
    @Environment(Navigator.self) private var nav
    var body: some View {
        let m = monitor, net = m.prefs.targets.first { $0.role == .internet }.flatMap { m.targets[$0.id] }
        HStack(spacing: 12) {
            Image(systemName: "waveform.path.ecg").foregroundStyle(Theme.cyan)
            cell("wifi", m.wifi.value.flatMap { $0.associated ? "\($0.rssi) dBm" : nil } ?? "Off", 58)
            HStack(spacing: 5) { Text("VPN"); Dot(color: m.vpn.connected ? Theme.ok : m.lanes[.vpn] == .failed ? Theme.bad : Theme.text3) }
            cell("globe", net?.milliseconds.map(Fmt.ms) ?? net?.failure.map { _ in "No reply" } ?? "—", 54)
            cell("cpu", m.system?.cpu.map { Fmt.pct($0.total) } ?? "—", 34)
            cell("memorychip", m.system?.memory.map { "\(Int(100 * Double($0.used) / Double($0.total)))%" } ?? "—", 34)
            Button { nav.show() } label: { Image(systemName: "macwindow") }.buttonStyle(.borderless).help("Open BetterVitals").accessibilityLabel("Open BetterVitals")
        }
        .font(Theme.num).foregroundStyle(Theme.text).padding(.horizontal, 14).frame(height: 34).fixedSize()
        .background(Theme.panel, in: .rect(cornerRadius: 9)).overlay { RoundedRectangle(cornerRadius: 9).stroke(Theme.line) }.preferredColorScheme(.dark)
    }
    private func cell(_ s: String, _ t: String, _ w: Double) -> some View { HStack(spacing: 5) { Image(systemName: s).foregroundStyle(Theme.text2); Text(t).frame(width: w, alignment: .leading) } }
}

struct PopoverView: View {
    var close: () -> Void
    @Environment(Monitor.self) private var monitor
    @Environment(Navigator.self) private var nav
    @State private var scope = ChartScope()

    var body: some View {
        let m = monitor, w = m.wifi.value, r = m.rates[m.primaryName], s = m.system
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: "waveform.path.ecg").foregroundStyle(Theme.cyan)
                Text("BetterVitals").font(.system(size: 13, weight: .semibold))
                if m.isPaused { Text("Paused").font(Theme.small).foregroundStyle(Theme.warn) }
                Spacer()
                Button { open(.settings) } label: { Image(systemName: "gearshape") }.buttonStyle(.borderless).accessibilityLabel("Settings")
                Menu { Button("Export report…") { close(); Task { await Report.export(m) } }; Button("Quit BetterVitals") { NSApp.terminate(nil) } } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("More")
            }.padding(.vertical, 10)
            rule
            line(.wifi, "wifi", "Wi-Fi", w?.associated == true ? (w?.ssid ?? "Name restricted") : "Not connected") {
                figures([("RSSI", w?.associated == true ? "\(w!.rssi) dBm" : "—"), ("SNR", w?.snr.map { "\($0) dB" } ?? "—"), ("Channel", w.map { "\($0.channel)" } ?? "—")])
            }
            rule
            line(.vpn, "checkmark.shield", "GlobalProtect", m.vpn.connected ? "Connected · \(m.vpn.tunnelInterface ?? "")" : m.vpn.installed ? "Not connected" : "Not installed") { EmptyView() }
            rule
            figures(m.prefs.targets.filter(\.enabled).prefix(4).map { t in (t.name, m.targets[t.id]?.milliseconds.map(Fmt.ms) ?? m.targets[t.id]?.failure.map { _ in "No reply" } ?? "—") }, spread: true).padding(.vertical, 9)
            rule
            figures([("CPU", s?.cpu.map { Fmt.pct($0.total) } ?? "—"), ("Memory", s?.memory.map { "\(Int(100 * Double($0.used) / Double($0.total)))%" } ?? "—"), ("Pressure", s?.memory.map { $0.pressure == .normal ? "Normal" : $0.pressure == .warning ? "Warning" : "Critical" } ?? "—"),
                     ("Disk", m.physicalDisk.map { Fmt.rate($0.readRate + $0.writeRate) } ?? "—")], spread: true).padding(.vertical, 9)
            rule
            Text("Latency, last 5 minutes").font(Theme.small).foregroundStyle(Theme.text2).padding(.top, 9)
            TimeChart(series: m.targetSeries().count <= 3 ? m.targetSeries() : m.targetSeries().map { var s = $0; s.name = ""; return s }, scope: scope, minimumTop: 20, height: 66, format: Fmt.ms).padding(.bottom, 6)
            rule
            HStack { Text("Throughput").foregroundStyle(Theme.text2); Spacer(); Text(r.map { "↓ \(Fmt.bps($0.rx))   ↑ \(Fmt.bps($0.tx))" } ?? "—") }.font(Theme.num).padding(.vertical, 9)
            rule
            Button { open(.events) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Last event").font(Theme.small).foregroundStyle(Theme.text2)
                    if let e = m.recentEvents.first { HStack(spacing: 6) { Dot(color: e.state.color); Text(Fmt.stamp(e.date)).foregroundStyle(Theme.text2); Text(e.title); Spacer() }.font(Theme.num).lineLimit(1) } else { Text("None").font(Theme.body) }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).padding(.vertical, 9)
            HStack(spacing: 8) {
                Button { open(nil) } label: { Text("Open BetterVitals").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
                Button { open(.tools) } label: { Text("Tools").frame(width: 60) }
                Button { m.togglePause() } label: { Text(m.isPaused ? "Resume" : "Pause").frame(width: 60) }
            }.padding(.bottom, 12)
        }
        .padding(.horizontal, 14).frame(width: 380).foregroundStyle(Theme.text).background(Theme.bg).tint(Theme.blue)
    }

    private func open(_ s: Screen?) { close(); nav.show(s) }
    private var rule: some View { Divider().overlay(Theme.line) }
    private func line(_ l: Lane, _ symbol: String, _ title: String, _ sub: String, @ViewBuilder _ c: () -> some View) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 16)).foregroundStyle(Theme.text2).frame(width: 22)
            VStack(alignment: .leading, spacing: 1) { Text(title).font(.system(size: 12, weight: .medium)); HStack(spacing: 5) { Dot(color: (monitor.lanes[l] ?? .noData).color); Text(sub).font(Theme.small).foregroundStyle(Theme.text2) } }
            Spacer()
            c()
        }.padding(.vertical, 9)
    }
    private func figures(_ f: [(String, String)], spread: Bool = false) -> some View {
        HStack(spacing: spread ? 0 : 14) {
            ForEach(Array(f.enumerated()), id: \.offset) { _, x in
                VStack(alignment: .leading, spacing: 1) { Text(x.1).font(.system(size: 12, weight: .medium)).monospacedDigit(); Text(x.0).font(Theme.small).foregroundStyle(Theme.text2) }
                    .lineLimit(1).frame(maxWidth: spread ? .infinity : nil, alignment: .leading)
            }
        }
    }
}
