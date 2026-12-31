import ServiceManagement
import SwiftUI
import VitalsCore

struct SettingsScreen: View {
    @Environment(Monitor.self) private var monitor
    @State private var tab = 0
    @State private var size: Int64 = 0
    @State private var confirmErase = false
    @State private var alertDenied = false
    @State private var login = SMAppService.mainApp.status == .enabled

    var body: some View {
        @Bindable var m = monitor
        Page(title: "Settings", subtitle: "Everything BetterVitals collects stays on this Mac") {
            Picker("", selection: $tab) { Text("Collection").tag(0); Text("Targets").tag(1); Text("Alerts").tag(2); Text("Menu bar").tag(3); Text("Privacy and storage").tag(4) }.pickerStyle(.segmented).labelsHidden().fixedSize()
        } content: {
            VStack(alignment: .leading, spacing: 0) {
                switch tab {
                case 0: collection($m.prefs)
                case 1: targets($m.prefs)
                case 2: alerts($m.prefs)
                case 3: menuBar($m.prefs)
                default: storage($m.prefs)
                }
            }.frame(maxWidth: 780, alignment: .leading).font(Theme.body)
        }
        .task { size = monitor.store.sizeOnDisk }
    }

    private func row(_ label: String, _ help: String = "", @ViewBuilder _ c: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(label).frame(width: 210, alignment: .leading)
            c().frame(width: 190, alignment: .leading)
            Text(help).font(Theme.small).foregroundStyle(Theme.text2)
            Spacer(minLength: 0)
        }.padding(.vertical, 4)
    }

    private func seconds(_ b: Binding<Double>, _ o: [Double]) -> some View {
        Picker("", selection: b) { ForEach(o, id: \.self) { Text($0 < 60 ? "\(Int($0)) seconds" : "\(Int($0 / 60)) min").tag($0) } }.labelsHidden().fixedSize()
    }
    private func num(_ b: Binding<Double>, _ r: ClosedRange<Double>, _ unit: String, step: Double = 1) -> some View {
        Stepper(value: b, in: r, step: step) { Text("\(b.wrappedValue.formatted()) \(unit)").monospacedDigit() }
    }

    @ViewBuilder private func collection(_ p: Binding<Preferences>) -> some View {
        Block("Polling intervals", first: true) {
            VStack(alignment: .leading, spacing: 0) {
                row("Wi-Fi") { seconds(p.wifiInterval, [1, 2, 5, 10, 30]) }
                row("Interfaces") { seconds(p.interfaceInterval, [1, 2, 5, 10, 30]) }
                row("Connectivity probes") { seconds(p.probeInterval, [1, 2, 5, 10, 30, 60]) }
                row("DNS lookups") { seconds(p.dnsInterval, [5, 15, 30, 60, 300]) }
                row("CPU, memory and disk") { seconds(p.systemInterval, [1, 2, 5, 10, 30]) }
                row("Processes", "Only while a screen shows them") { seconds(p.processInterval, [2, 4, 10, 30]) }
                row("On battery", "Multiplies every interval") { Picker("", selection: p.batteryMultiplier) { Text("Same rate").tag(1.0); Text("2 times slower").tag(2.0); Text("5 times slower").tag(5.0) }.labelsHidden().fixedSize() }
            }
        }
        Block("What counts as a problem") {
            VStack(alignment: .leading, spacing: 0) {
                row("Low Wi-Fi signal", "Held for 10 seconds") { num(p.rssiLow, -90 ... -50, "dBm") }
                row("Target unreachable") { Stepper(value: p.failuresToDown, in: 1...20) { Text("\(p.wrappedValue.failuresToDown) failures in a row") } }
                row("Latency spike", "Compared with the recent median") { num(p.spikeFactor, 1.5...20, "times median", step: 0.5) }
                row("Smallest spike", "Ignores small rises") { num(p.spikeFloorMs, 5...1000, "ms above", step: 5) }
                row("High CPU") { num(p.cpuHighPercent, 20...100, "%", step: 5) }
                row("High CPU must last") { num(p.cpuHighSeconds, 5...600, "seconds", step: 5) }
                row("Low disk space") { num(p.diskLowGB, 1...500, "GB available") }
                row("Slow disk I/O", "Mean per operation, for 10 seconds") { num(p.diskSlowMs, 5...5000, "ms", step: 5) }
            }
        }
        Block("Startup") {
            row("Open at login") {
                Toggle("", isOn: Binding(get: { login }, set: { v in
                    try? v ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
                    login = SMAppService.mainApp.status == .enabled
                })).labelsHidden()
            }
        }
    }

    @ViewBuilder private func targets(_ p: Binding<Preferences>) -> some View {
        Block("Connectivity targets", note: "Probed continuously for latency, jitter and loss", first: true, trailing: {
            Button("Add target") { p.wrappedValue.targets.append(.init(name: "New target", role: .custom, host: "", enabled: false)) }.controlSize(.small)
        }) {
            VStack(spacing: 0) {
                ForEach(p.targets) { t in
                    HStack(spacing: 10) {
                        Toggle("Enabled", isOn: t.enabled).labelsHidden().toggleStyle(.checkbox)
                        TextField("Name", text: t.name).frame(width: 130)
                        if t.wrappedValue.role == .custom || t.wrappedValue.role == .internet { TextField("Host or address", text: t.host).frame(width: 190) }
                        else {
                            Picker("", selection: t.automatic) { Text("Automatic").tag(true); Text("Address").tag(false) }.labelsHidden().frame(width: 100)
                            if t.wrappedValue.automatic { Text(monitor.address(of: t.wrappedValue).0 ?? monitor.address(of: t.wrappedValue).1 ?? "").foregroundStyle(Theme.text2).frame(width: 180, alignment: .leading) }
                            else { TextField("Host or address", text: t.host).frame(width: 180) }
                        }
                        Picker("", selection: t.method) { Text("ICMP").tag(ProbeTarget.Method.icmp); Text("TCP").tag(ProbeTarget.Method.tcp) }.labelsHidden().frame(width: 76)
                        if t.wrappedValue.method == .tcp { TextField("Port", value: t.port, format: .number.grouping(.never)).frame(width: 56) }
                        Spacer(minLength: 0)
                        if t.wrappedValue.role == .custom { Button { p.wrappedValue.targets.removeAll { $0.id == t.id } } label: { Image(systemName: "trash") }.buttonStyle(.borderless).accessibilityLabel("Remove \(t.wrappedValue.name)") }
                    }.textFieldStyle(.roundedBorder).padding(.vertical, 6)
                    Divider().overlay(Theme.grid)
                }
            }
            Note(text: "The automatic VPN target is the first resolver the VPN pushes. Choose Address to probe another host inside your network.").padding(.top, 6)
        }
        Block("DNS probe") { row("Name to look up", "Sent to each active resolver") { TextField("Name", text: p.dnsProbeName).textFieldStyle(.roundedBorder) } }
    }

    @ViewBuilder private func alerts(_ p: Binding<Preferences>) -> some View {
        Block("Notifications", first: true) {
            row("Send alerts") {
                Toggle("", isOn: Binding(get: { p.wrappedValue.alertsEnabled }, set: { v in
                    guard v else { p.wrappedValue.alertsEnabled = false; return }
                    Task { let ok = await monitor.alerts.enable(); p.wrappedValue.alertsEnabled = ok; alertDenied = !ok }
                })).labelsHidden()
            }
            if alertDenied { Note(text: "macOS is blocking notifications for BetterVitals. Allow them in System Settings, Notifications.", symbol: "bell.slash") }
            row("Repeat at most every", "For each kind of alert") { seconds(p.alertCooldown, [30, 60, 120, 300, 900]) }
        }
        Block("Alert me about") {
            LazyVGrid(columns: [.init(.fixed(280), alignment: .leading), .init(.fixed(280), alignment: .leading)], alignment: .leading, spacing: 8) {
                ForEach(p.alertRules) { r in Toggle(r.wrappedValue.kind.title, isOn: r.enabled).toggleStyle(.checkbox) }
            }.disabled(!p.wrappedValue.alertsEnabled)
        }
    }

    @ViewBuilder private func menuBar(_ p: Binding<Preferences>) -> some View {
        Block("Menu bar", first: true) {
            row("Show in menu bar", "Keeps monitoring with the window closed") { Toggle("", isOn: p.showMenuBar).labelsHidden() }
            row("Wi-Fi signal and VPN") { Toggle("", isOn: p.menuBarNetwork).labelsHidden() }.disabled(!p.wrappedValue.showMenuBar)
            row("Throughput") { Toggle("", isOn: p.menuBarThroughput).labelsHidden() }.disabled(!p.wrappedValue.showMenuBar)
            row("CPU and memory") { Toggle("", isOn: p.menuBarSystem).labelsHidden() }.disabled(!p.wrappedValue.showMenuBar)
        }
        Block("Floating strip") { row("Show floating strip", "Stays above other windows") { Toggle("", isOn: p.showFloatingStrip).labelsHidden() } }
    }

    @ViewBuilder private func storage(_ p: Binding<Preferences>) -> some View {
        Block("History", first: true) {
            row("Full-resolution samples") { Stepper(value: p.rawRetentionDays, in: 1...30) { Text("\(p.wrappedValue.rawRetentionDays) days") } }
            row("One-minute averages") { Stepper(value: p.rollupRetentionDays, in: 7...730, step: 7) { Text("\(p.wrappedValue.rollupRetentionDays) days") } }
            row("Events") { Stepper(value: p.eventRetentionDays, in: 7...730, step: 7) { Text("\(p.wrappedValue.eventRetentionDays) days") } }
            row("Size on disk") { Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
            HStack {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([monitor.store.url]) }
                Button("Erase history…", role: .destructive) { confirmErase = true }
            }.padding(.top, 6)
            .confirmationDialog("Erase all stored samples and events?", isPresented: $confirmErase) {
                Button("Erase History", role: .destructive) { Task { await monitor.eraseHistory(); size = monitor.store.sizeOnDisk } }
            } message: { Text("This cannot be undone. Settings are kept.") }
        }
        Block("Privacy") {
            row("Mask BSSIDs on screen") { Toggle("", isOn: p.maskBSSID).labelsHidden() }
            row("Location access", "Needed only for SSID and BSSID") { Button(monitor.needsLocation ? "Allow…" : "Granted") { monitor.requestLocation() }.disabled(!monitor.needsLocation) }
            Note(text: "Outbound traffic is limited to your probe targets, DNS probes, and tools you run yourself. There is no telemetry.").padding(.top, 6)
        }
    }
}
