import SwiftUI
import VitalsCore

@main
struct BetterVitalsApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window("BetterVitals", id: "main") {
            if let m = delegate.monitor { RootView().environment(m).environment(delegate.history).environment(delegate.nav) }
            else { ContentUnavailableView("Storage unavailable", systemImage: "externaldrive.badge.xmark", description: Text(delegate.failure ?? "")) }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1360, height: 860)
        .commands {
            CommandGroup(replacing: .appSettings) { Button("Settings…") { delegate.nav.show(.settings) }.keyboardShortcut(",") }
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Monitor") {
                Button(delegate.monitor?.isPaused == true ? "Resume Monitoring" : "Pause Monitoring") { delegate.monitor?.togglePause() }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                Button("Export Diagnostic Report…") { if let m = delegate.monitor { Task { await Report.export(m) } } }.keyboardShortcut("e")
                Divider()
                ForEach(Array(Screen.allCases.prefix(9).enumerated()), id: \.element) { i, s in
                    Button(s.title) { delegate.nav.show(s) }.keyboardShortcut(KeyEquivalent(Character("\(i + 1)")))
                }
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var monitor: Monitor?
    private(set) var failure: String?
    let history = HistoryCache()
    let nav = Navigator()
    private var status: StatusController?
    private var activity: NSObjectProtocol?

    override init() {
        super.init()
        do { monitor = try Monitor() } catch { failure = "\(error)" }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        guard let monitor else { return }
        // Opt out of App Nap: it would stretch sampling intervals whenever the window is hidden. Idle sleep stays allowed.
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Continuous monitoring")
        monitor.start()
        status = StatusController(monitor: monitor, history: history, nav: nav)
        if let s = UserDefaults.standard.string(forKey: "screen").flatMap(Screen.init) { nav.screen = s }
    }

    // Monitoring continues from the menu bar when the window is closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { monitor?.prefs.showMenuBar != true }

    func applicationShouldTerminate(_ a: NSApplication) -> NSApplication.TerminateReply {
        guard let monitor else { return .terminateNow }
        Task { await monitor.shutdown(); a.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}

enum Screen: String, CaseIterable, Identifiable {
    case live, wifi, vpn, interfaces, traffic, dns, system, cpu, memory, disk, processes, events, tools, settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .live: "Live"; case .wifi: "Wi-Fi"; case .vpn: "GlobalProtect"; case .interfaces: "Interfaces"; case .traffic: "Traffic"
        case .dns: "DNS & Routing"; case .cpu: "CPU"; case .memory: "Memory"; case .disk: "Disk"; case .processes: "Processes"
        case .system: "System Info"; case .events: "Events"; case .tools: "Tools"; case .settings: "Settings"
        }
    }
    var symbol: String {
        switch self {
        case .live: "waveform.path.ecg"; case .wifi: "wifi"; case .vpn: "checkmark.shield"; case .interfaces: "cable.connector"
        case .traffic: "arrow.up.arrow.down"; case .dns: "arrow.triangle.branch"; case .cpu: "cpu"; case .memory: "memorychip"
        case .disk: "internaldrive"; case .processes: "list.bullet.rectangle"; case .events: "calendar.day.timeline.left"
        case .system: "desktopcomputer"; case .tools: "wrench.and.screwdriver"; case .settings: "gearshape"
        }
    }
    static let groups: [(String, [Screen])] = [
        ("", [.live]), ("Network", [.wifi, .vpn, .interfaces, .traffic, .dns]), ("System", [.system, .cpu, .memory, .disk, .processes]),
        ("Investigate", [.events, .tools]), ("", [.settings]),
    ]
}

@Observable final class Navigator {
    var screen = Screen.live { didSet { UserDefaults.standard.set(screen.rawValue, forKey: "screen") } }
    @ObservationIgnored var openWindow: (() -> Void)?
    /// Shared so that the range and cursor carry over between screens.
    let scope = ChartScope()
    let tools = ToolSession()

    func show(_ s: Screen? = nil) {
        if let s { screen = s }
        openWindow?()
        NSApp.activate()
    }
}

struct RootView: View {
    @Environment(Navigator.self) private var nav
    @Environment(Monitor.self) private var monitor
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(Theme.line).frame(width: 1)
            screen.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.bg)
        .frame(minWidth: 1080, minHeight: 680)
        .tint(Theme.blue)
        .preferredColorScheme(.dark)
        .ignoresSafeArea()
        .onAppear { nav.openWindow = { openWindow(id: "main") } }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "waveform.path.ecg").foregroundStyle(Theme.cyan).font(.system(size: 15, weight: .semibold))
                Text("BetterVitals").font(.system(size: 14, weight: .semibold))
            }
            .padding(.horizontal, 16).padding(.top, 44).padding(.bottom, 10)
            ForEach(Array(Screen.groups.enumerated()), id: \.offset) { _, g in
                if !g.0.isEmpty { Text(g.0).font(Theme.small).foregroundStyle(Theme.text3).padding(.leading, 16).padding(.top, 14).padding(.bottom, 3) }
                else { Spacer().frame(height: g.1 == [.settings] ? 14 : 0) }
                ForEach(g.1) { SidebarRow(screen: $0) }
            }
            Spacer()
            Divider().overlay(Theme.line)
            HStack(spacing: 6) {
                Dot(color: monitor.isPaused ? Theme.warn : Theme.ok)
                Text(monitor.isPaused ? "Paused" : monitor.power.onBattery ? "Monitoring (battery)" : "Monitoring").font(Theme.small).foregroundStyle(Theme.text2)
                Spacer()
                Button { monitor.togglePause() } label: { Image(systemName: monitor.isPaused ? "play.fill" : "pause.fill") }
                    .buttonStyle(.borderless).help(monitor.isPaused ? "Resume monitoring" : "Pause monitoring")
                    .accessibilityLabel(monitor.isPaused ? "Resume monitoring" : "Pause monitoring")
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
        .frame(width: 188).background(Theme.sidebar).foregroundStyle(Theme.text)
    }

    @ViewBuilder private var screen: some View {
        switch nav.screen {
        case .live: LiveScreen(scope: nav.scope); case .wifi: WiFiScreen(scope: nav.scope); case .vpn: VPNScreen(scope: nav.scope)
        case .interfaces: InterfacesScreen(scope: nav.scope); case .traffic: TrafficScreen(scope: nav.scope); case .dns: DNSScreen(scope: nav.scope)
        case .cpu: CPUScreen(scope: nav.scope); case .memory: MemoryScreen(scope: nav.scope); case .disk: DiskScreen(scope: nav.scope)
        case .processes: ProcessesScreen(); case .events: EventsScreen(scope: nav.scope); case .tools: ToolsScreen(session: nav.tools)
        case .system: SystemInfoScreen(); case .settings: SettingsScreen()
        }
    }
}

struct SidebarRow: View {
    var screen: Screen
    @Environment(Navigator.self) private var nav
    @Environment(Monitor.self) private var monitor
    @State private var hover = false

    private var alert: LaneState? {
        let l: Lane? = switch screen { case .wifi: .wifi; case .vpn: .vpn; case .dns: .dns; case .cpu: .cpu; case .memory: .memory; case .disk: .disk; default: nil }
        return l.flatMap { monitor.lanes[$0] }.flatMap { $0 == .failed || $0 == .degraded ? $0 : nil }
    }

    var body: some View {
        let on = nav.screen == screen
        Button { nav.screen = screen } label: {
            HStack(spacing: 9) {
                Image(systemName: screen.symbol).frame(width: 18).foregroundStyle(on ? Theme.cyan : Theme.text2)
                Text(screen.title).foregroundStyle(on ? Theme.text : Theme.text2)
                Spacer(minLength: 0)
                if let alert { Dot(color: alert.color).help(alert.title) }
            }
            .font(.system(size: 13)).padding(.horizontal, 8).frame(height: 27)
            .background(on ? Theme.raised : hover ? Theme.raised.opacity(0.5) : .clear, in: .rect(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).padding(.horizontal, 8).onHover { hover = $0 }
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
