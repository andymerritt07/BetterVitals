import SwiftUI
import VitalsCore

// MARK: - GlobalProtect

struct VPNScreen: View {
    var scope: ChartScope
    @Environment(Monitor.self) private var monitor
    @State private var tab = 0
    @State private var logPath = GlobalProtect.eventLog
    @State private var logFilter = ""
    @State private var lines: [String] = []
    @State private var history: [NetEvent] = []

    var body: some View {
        let m = monitor, v = m.vpn
        Page(title: "GlobalProtect", subtitle: v.clientVersion.map { "Client \($0) · \(v.serviceRunning ? "service running" : "service not running")" } ?? "Client not installed", scrolls: false) {
            RangePicker(scope: scope)
        } content: {
            if !v.installed {
                ContentUnavailableView("GlobalProtect is not installed", systemImage: "shield.slash", description: Text("BetterVitals looked for \(GlobalProtect.appPath)."))
            } else {
                HStack(spacing: 0) {
                    main.padding(.horizontal, 20)
                    details
                }
            }
        }
        .task(id: m.eventRevision) {
            let now = Date.now.timeIntervalSince1970
            history = await m.store.events(from: now - 90 * 86400, to: now).filter { $0.category == .vpn }
        }
        .loadsHistory(keys, scope)
    }

    private var keys: [String] { monitor.prefs.targets.filter { $0.role == .vpn }.map(\.seriesKey) + (monitor.vpn.tunnelInterface.map { ["if.\($0).rx", "if.\($0).tx"] } ?? []) }

    private var main: some View {
        let m = monitor, v = m.vpn
        let week = history.filter { $0.date > Date.now.addingTimeInterval(-7 * 86400) }
        func n(_ k: EventKind) -> Int { week.filter { $0.kind == k }.count }
        return VStack(alignment: .leading, spacing: 0) {
            StatStrip(items: [
                .init(label: "State", value: v.connected ? "Connected" : m.lanes[.vpn] == .failed ? "Dropped" : "Not connected", note: m.session.lastChange.map { "since \(Fmt.stamp($0))" } ?? "",
                      color: v.connected ? Theme.ok : m.lanes[.vpn] == .failed ? Theme.bad : Theme.text),
                .init(label: "Session", value: v.connected ? m.session.connectedAt.map { Fmt.duration(m.clock - $0.timeIntervalSince1970) } ?? "—" : "—", note: m.session.transport.map { "\($0) tunnel" } ?? ""),
                .init(label: "Drops, 7 days", value: v.logReadable ? "\(n(.vpnDropped))" : "—", note: "Unplanned, from client log"),
                .init(label: "Restores, 7 days", value: v.logReadable ? "\(n(.vpnRestored))" : "—", note: "\(n(.vpnDisconnected)) disconnects"),
            ])
            if let t = m.prefs.targets.first(where: { $0.role == .vpn && $0.enabled }) {
                TimeChart(series: [.init(key: t.seriesKey, name: "Latency to \(m.targets[t.id]?.address ?? t.name)", color: Theme.blue)], scope: scope, minimumTop: 40, height: 76, format: Fmt.ms, showsTime: v.tunnelInterface == nil)
            }
            if let t = v.tunnelInterface { TimeChart(series: m.trafficSeries(t), scope: scope, minimumTop: 1e5, height: 66, format: Fmt.bps).padding(.top, 6) }
            Picker("", selection: $tab) { Text("Connection history").tag(0); Text("Tunnel routes").tag(1); Text("Client logs").tag(2) }
                .pickerStyle(.segmented).labelsHidden().fixedSize().padding(.vertical, 10)
            switch tab {
            case 0:
                Table(history) {
                    TableColumn("Time") { Text(Fmt.dayClock.string(from: $0.date)) }.width(112)
                    TableColumn("Observed state") { e in HStack(spacing: 6) { Dot(color: e.state.color); Text(e.title) } }.width(min: 170)
                    TableColumn("Detail") { Text($0.detail).foregroundStyle(Theme.text2) }.width(min: 220)
                    TableColumn("Source") { Text($0.source).foregroundStyle(Theme.text2) }.width(130)
                }.dataTable()
            case 1:
                RouteTableView(routes: m.routes.filter { $0.interface == v.tunnelInterface })
            default: logs
            }
        }
    }

    private var logs: some View {
        let shown = logFilter.isEmpty ? lines : lines.filter { $0.localizedCaseInsensitiveContains(logFilter) }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Log", selection: $logPath) { ForEach(GlobalProtect.logFiles, id: \.self) { Text(($0 as NSString).lastPathComponent).tag($0) } }.fixedSize()
                TextField("Filter lines", text: $logFilter).textFieldStyle(.roundedBorder).frame(width: 220)
                Text("\(shown.count) lines, newest last").font(Theme.small).foregroundStyle(Theme.text3)
                Spacer()
                Button("Reload") { Task { await load() } }
            }.controlSize(.small)
            if GlobalProtect.logFiles.isEmpty { Note(text: "No client log is readable by this user.", symbol: "lock") }
            LogView(text: shown.suffix(3000).joined(separator: "\n"))
        }
        .padding(.bottom, 12).task(id: logPath) { await load() }
    }

    private func load() async { let p = logPath; lines = await Prober.offload { LogTail.tail(p) } }

    private var details: some View {
        let m = monitor, v = m.vpn, off = "Not connected"
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Session").font(Theme.section).padding(.vertical, 12)
                KV("Portal", v.portal ?? m.session.portal)
                KV("Gateway", m.reading(nil, v.connected ? m.session.gateway : nil, v.logReadable ? off : "Client log not readable"))
                KV("Tunnel", m.reading(nil, v.tunnelInterface, off)); KV("Assigned IP", m.reading(nil, v.assignedIP, off))
                KV("Tunnel MTU", m.reading(nil, m.interfaces.first { $0.name == v.tunnelInterface }.map { "\($0.mtu)" }, off))
                KV("Connect method", m.reading(nil, m.session.connectMethod, "Not in client log"))
                Divider().overlay(Theme.line).padding(.vertical, 8)
                Text("Routing").font(Theme.section).padding(.bottom, 4)
                let mine = m.routes.filter { $0.interface == v.tunnelInterface }
                KV("Tunnel routes", v.connected ? "\(mine.count)" : nil)
                KV("Default route", v.connected ? (mine.contains(where: \.isDefault) ? "Through tunnel" : "Outside tunnel (split)") : nil)
                Divider().overlay(Theme.line).padding(.vertical, 8)
                Text("DNS pushed by VPN").font(Theme.section).padding(.bottom, 4)
                if v.dnsServers.isEmpty { Text("None").font(Theme.body).foregroundStyle(Theme.text3) }
                ForEach(v.dnsServers, id: \.self) { Text($0).font(Theme.num).textSelection(.enabled).padding(.vertical, 2) }
                if !v.searchDomains.isEmpty { Text(v.searchDomains.joined(separator: ", ")).font(Theme.small).foregroundStyle(Theme.text2).textSelection(.enabled).padding(.top, 4) }
                Note(text: "Read-only. BetterVitals never changes VPN settings.").padding(.top, 16)
            }.padding(.horizontal, 16).padding(.bottom, 16)
        }.inspectorColumn()
    }
}

/// NSTextView-backed so long logs scroll, select and copy like any Mac text.
struct LogView: NSViewRepresentable {
    var text: String
    func makeNSView(context: Context) -> NSScrollView {
        let s = NSTextView.scrollableTextView(), t = s.documentView as! NSTextView
        t.isEditable = false
        t.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        t.textColor = NSColor(Theme.text); t.backgroundColor = NSColor(Theme.panel)
        t.textContainerInset = .init(width: 8, height: 8)
        t.usesFindBar = true
        s.hasHorizontalScroller = true
        t.isHorizontallyResizable = true
        t.textContainer?.widthTracksTextView = false
        t.textContainer?.size = .init(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        return s
    }
    func updateNSView(_ s: NSScrollView, context: Context) {
        let t = s.documentView as! NSTextView
        guard t.string != text else { return }
        let atEnd = s.contentView.bounds.maxY >= t.frame.height - 40
        if text.hasPrefix(t.string), !t.string.isEmpty {
            t.textStorage?.append(NSAttributedString(string: String(text.dropFirst(t.string.count)), attributes: t.typingAttributes.merging([.font: t.font!, .foregroundColor: NSColor(Theme.text)]) { $1 }))
        } else { t.string = text }
        if atEnd { t.scrollToEndOfDocument(nil) }
    }
}

struct RouteTableView: View {
    var routes: [Route]
    @State private var sort: [KeyPathComparator<Route>] = []
    var body: some View {
        Table(routes.sorted(using: sort), sortOrder: $sort) {
            TableColumn("Destination", value: \.destination).width(min: 180)
            TableColumn("Gateway", value: \.gateway).width(min: 160)
            TableColumn("Interface", value: \.interface).width(80)
            TableColumn("Flags", value: \.flags).width(80)
            TableColumn("Family") { Text($0.isIPv6 ? "IPv6" : "IPv4").foregroundStyle(Theme.text2) }.width(50)
            TableColumn("Scope") { Text($0.isScoped ? "Interface-scoped" : "Global").foregroundStyle(Theme.text2) }.width(110)
        }.dataTable()
    }
}

// MARK: - Interfaces

struct InterfacesScreen: View {
    var scope: ChartScope
    @Environment(Monitor.self) private var monitor
    @State private var selection: String?
    @State private var showIdle = false
    @AppStorage("interfaces.tab") private var tab = 0

    var body: some View {
        let m = monitor
        let list = m.interfaces.filter { showIdle || $0.isActive || $0.kind == .wifi || ($0.kind == .ethernet && $0.isRunning) }
        let cur = m.interfaces.first { $0.name == (selection ?? m.primary.interface) }
        Page(title: "Interfaces", subtitle: "\(m.interfaces.filter(\.isActive).count) active of \(m.interfaces.count)", scrolls: false) {
            HStack { Toggle("Show inactive", isOn: $showIdle).toggleStyle(.checkbox); RangePicker(scope: scope) }.controlSize(.small)
        } content: {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    Table(list, selection: $selection) {
                        TableColumn("Interface") { i in HStack(spacing: 6) { Dot(color: i.isActive ? Theme.ok : Theme.line); Text(i.name) } }.width(80)
                        TableColumn("Name", value: \.displayName).width(min: 100)
                        TableColumn("Type") { Text($0.kind.rawValue) }.width(90)
                        TableColumn("IPv4") { Text($0.ipv4.first ?? "—") }.width(110)
                        TableColumn("MTU") { Text("\($0.mtu)") }.width(48)
                        TableColumn("Receive") { i in Text(m.rates[i.name].map { Fmt.bps($0.rx) } ?? "—") }.width(80)
                        TableColumn("Transmit") { i in Text(m.rates[i.name].map { Fmt.bps($0.tx) } ?? "—") }.width(80)
                        TableColumn("Errors") { i in Text("\(i.counters.rxErrors + i.counters.txErrors)").foregroundStyle(i.counters.rxErrors + i.counters.txErrors > 0 ? Theme.warn : Theme.text2) }.width(56)
                    }.dataTable()
                    if let cur {
                        Divider().overlay(Theme.line)
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 10) {
                                Picker("", selection: $tab) { Text("Troubleshoot").tag(0); Text("Throughput").tag(1) }.pickerStyle(.segmented).labelsHidden().fixedSize()
                                Text("\(cur.displayName) (\(cur.name))").font(Theme.small).foregroundStyle(Theme.text3)
                                Spacer()
                                if tab == 0 {
                                    if let c = m.interfaceChecks[cur.name] { Text("Tested \(Fmt.stamp(c.date))").font(Theme.small).foregroundStyle(Theme.text3) }
                                    Button(m.checking == cur.name ? "Testing…" : "Run tests") { Task { await m.checkInterface(cur) } }.disabled(m.checking != nil || !cur.isActive || cur.ipv4.isEmpty)
                                }
                            }.controlSize(.small).frame(height: 40)
                            if tab == 1 { TimeChart(series: m.trafficSeries(cur.name), scope: scope, minimumTop: 1e4, height: 150, format: Fmt.bps) }
                            else {
                                ScrollView {
                                    VStack(alignment: .leading, spacing: 0) {
                                        FindingList(findings: m.interfaceFindings(cur))
                                        if m.interfaceChecks[cur.name] == nil, cur.isActive, !cur.ipv4.isEmpty { Note(text: "Run tests to ping the router and 1.1.1.1, try full-size packets and DHCP's DNS servers, and load Apple's sign-in test page, all through \(cur.name).").padding(.vertical, 10) }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 20).padding(.bottom, 10).frame(height: tab == 1 ? 210 : 340, alignment: .top)
                    }
                }
                if let cur { detail(cur) }
            }
        }
        .loadsHistory(cur.map { m.trafficSeries($0.name).map(\.key) } ?? [], scope)
        .task(id: cur?.name) {
            guard let n = cur?.name else { return }
            while !Task.isCancelled { await m.refreshDetail(n); try? await Task.sleep(for: .seconds(10)) }
        }
    }

    private func detail(_ i: InterfaceInfo) -> some View {
        let c = i.counters, r = monitor.rates[i.name], d = monitor.interfaceDetails[i.name]
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("\(i.displayName) (\(i.name))").font(Theme.section).padding(.vertical, 12)
                KV("State", i.isUp ? (i.isRunning ? "Up, running" : "Up, no link") : "Down")
                KV("MAC address", i.mac.isEmpty ? nil : i.mac); KV("MTU", "\(i.mtu)")
                KV("Link speed", i.kind == .wifi ? .unavailable("Wi-Fi has no fixed link speed. See the transmit rate on the Wi-Fi screen.") : i.linkSpeed > 0 ? .value(Fmt.bps(Double(i.linkSpeed)), at: .distantFuture) : .unavailable("The driver reports no link speed"))
                Divider().overlay(Theme.line).padding(.vertical, 8)
                Text("Addresses").font(Theme.section).padding(.bottom, 4)
                if let d {
                    if d.addresses.isEmpty { Text("None").font(Theme.body).foregroundStyle(Theme.text3) }
                    ForEach(d.addresses) { a in
                        VStack(alignment: .leading, spacing: 0) {
                            Text("\(a.address)/\(a.prefix)").textSelection(.enabled)
                            if !a.tags.isEmpty { Text(a.tags.joined(separator: ", ")).foregroundStyle(Theme.text3) }
                        }.font(Theme.smallNum).padding(.vertical, 1.5)
                    }
                    if let b = d.broadcast { KV("Broadcast", b) }
                    if d.method != nil || d.router != nil {
                        Divider().overlay(Theme.line).padding(.vertical, 8)
                        Text("Configuration").font(Theme.section).padding(.bottom, 4)
                        KV("Assigned by", d.method); KV("Router", d.router)
                        if let s = d.dhcpServer { KV("DHCP server", s) }
                        if let l = d.leaseStart { KV("Lease started", Fmt.stamp(l)) }
                        if let l = d.leaseEnd { KV("Lease ends", Fmt.dayClock.string(from: l)) }
                        if !d.dhcpDNS.isEmpty { KV("DNS from DHCP", d.dhcpDNS.joined(separator: ", ")) }
                        if let x = d.domain { KV("Domain", x) }
                    }
                    Divider().overlay(Theme.line).padding(.vertical, 8)
                    Text("Link").font(Theme.section).padding(.bottom, 4)
                    if let x = d.status { KV("Status", x) }
                    if let x = d.media { KV("Media", x) }
                    if let x = d.quality { KV("Link quality", x) }
                    if let x = d.downlink { KV("Estimated down", x) }
                    if let x = d.uplink { KV("Estimated up", x) }
                    if let x = d.maxMTU { KV("Largest MTU", "\(x)") }
                    if let p = d.priority { KV("Service order", "\(p) of \(d.services)") }
                    Text(d.flags.joined(separator: " ")).font(Theme.smallNum).foregroundStyle(Theme.text3).padding(.top, 4).help("Interface flags")
                    if !d.offloads.isEmpty { Text(d.offloads.joined(separator: " ")).font(Theme.smallNum).foregroundStyle(Theme.text3).padding(.top, 2).help("Hardware offload options") }
                } else { Text("Reading…").font(Theme.body).foregroundStyle(Theme.text3) }
                Divider().overlay(Theme.line).padding(.vertical, 8)
                Text("Counters since boot").font(Theme.section).padding(.bottom, 4)
                KV("Bytes in", Fmt.bytes(c.rxBytes)); KV("Bytes out", Fmt.bytes(c.txBytes))
                KV("Packets in", Fmt.count(c.rxPackets)); KV("Packets out", Fmt.count(c.txPackets))
                KV("Errors in / out", "\(c.rxErrors) / \(c.txErrors)"); KV("Drops in", "\(c.rxDrops)"); KV("Collisions", "\(c.collisions)")
                KV("Packet rate", r.map { "\(Int($0.rxPackets)) in, \(Int($0.txPackets)) out /s" })
            }.padding(.horizontal, 16).padding(.bottom, 16)
        }.inspectorColumn()
    }
}

// MARK: - Traffic

struct TrafficScreen: View {
    var scope: ChartScope
    @Environment(Monitor.self) private var monitor
    @State private var sort = [KeyPathComparator(\ProcessRow.netTotal, order: .reverse)]

    var body: some View {
        let m = monitor, r = m.rates[m.primaryName], t = m.vpn.tunnelInterface
        let rows = m.processes.filter { $0.netIn != nil }.sorted(using: sort)
        Page(title: "Traffic", subtitle: "Primary interface \(m.primaryName)", scrolls: false) { RangePicker(scope: scope) } content: {
            VStack(alignment: .leading, spacing: 0) {
                StatStrip(items: [
                    .init("Receive", r.map { Fmt.bps($0.rx) }, note: r.map { "\(Int($0.rxPackets)) packets/s" } ?? ""),
                    .init("Transmit", r.map { Fmt.bps($0.tx) }, note: r.map { "\(Int($0.txPackets)) packets/s" } ?? ""),
                    .init("VPN receive", t.flatMap { m.rates[$0] }.map { Fmt.bps($0.rx) }, note: t ?? "No tunnel"),
                    .init("VPN transmit", t.flatMap { m.rates[$0] }.map { Fmt.bps($0.tx) }, note: t == nil ? "" : "Also counted on \(m.primaryName)"),
                ])
                TimeChart(series: m.trafficSeries(m.primaryName), scope: scope, minimumTop: 1e5, height: 130, format: Fmt.bps, showsTime: t == nil)
                if let t { TimeChart(series: m.trafficSeries(t).map { var s = $0; s.name = "VPN " + s.name.lowercased(); return s }, scope: scope, minimumTop: 1e5, height: 70, format: Fmt.bps).padding(.top, 6) }
                Block("By process", note: m.processDate.map { "From nettop, updated \(Fmt.stamp($0)). Sampled only while this screen is open." } ?? "Collecting first samples…") {
                    Table(rows, sortOrder: $sort) {
                        TableColumn("Process", value: \.name).width(min: 200)
                        TableColumn("PID", value: \.pid) { Text(verbatim: "\($0.pid)") }.width(60)
                        TableColumn("Receive", value: \.netInSort) { Text(Fmt.bps(($0.netIn ?? 0) * 8)) }.width(100)
                        TableColumn("Transmit", value: \.netOutSort) { Text(Fmt.bps(($0.netOut ?? 0) * 8)) }.width(100)
                        TableColumn("Total", value: \.netTotal) { Text(Fmt.bps($0.netTotal * 8)) }.width(100)
                    }.dataTable()
                }.frame(maxHeight: .infinity)
            }.padding(.horizontal, 20)
        }
        .loadsHistory(m.trafficSeries(m.primaryName).map(\.key) + (t.map { m.trafficSeries($0).map(\.key) } ?? []), scope)
        .task { await m.watchProcesses(network: true) }
    }
}

extension ProcessRow {
    var netInSort: Double { netIn ?? -1 }
    var netOutSort: Double { netOut ?? -1 }
    var readSort: Double { diskRead ?? -1 }
    var writeSort: Double { diskWrite ?? -1 }
}

// MARK: - DNS and routing

struct DNSScreen: View {
    var scope: ChartScope
    @Environment(Monitor.self) private var monitor
    @State private var tab = 0
    @State private var family = 0

    var body: some View {
        let m = monitor
        let series = m.dnsServers.prefix(4).enumerated().map { ChartSeries(key: "dns.\($1)", name: $1, color: Theme.series[($0 + 1) % Theme.series.count], maxGap: m.prefs.dnsInterval * 4) }
        Page(title: "DNS & Routing", subtitle: "Probe name \(m.prefs.dnsProbeName), sent directly to each active resolver", scrolls: false) { RangePicker(scope: scope) } content: {
            VStack(alignment: .leading, spacing: 0) {
                Block("Lookup time", first: true) { TimeChart(series: series, scope: scope, minimumTop: 40, height: 110, format: Fmt.ms) }
                Picker("", selection: $tab) { Text("Resolvers").tag(0); Text("Lookup history").tag(1); Text("Routes").tag(2) }
                    .pickerStyle(.segmented).labelsHidden().fixedSize().padding(.vertical, 12)
                switch tab {
                case 0:
                    Table(m.resolvers) {
                        TableColumn("Scope") { Text($0.isScoped ? "Scoped #\($0.number)" : "Default #\($0.number)") }.width(80)
                        TableColumn("Servers") { r in Text(r.servers.isEmpty ? (r.options.isEmpty ? "—" : r.options) : r.servers.joined(separator: ", ")) }.width(min: 180)
                        TableColumn("Latest lookup") { r in latest(r) }.width(120)
                        TableColumn("Domain") { Text($0.domain.orDash) }.width(min: 90)
                        TableColumn("Search domains") { r in Text(r.searchDomains.joined(separator: ", ").orDash).help(r.searchDomains.joined(separator: "\n")) }.width(min: 160)
                        TableColumn("Interface") { Text($0.interface.orDash) }.width(64)
                        TableColumn("Order") { Text(verbatim: "\($0.order)").foregroundStyle(Theme.text2) }.width(56)
                    }.dataTable()
                case 1:
                    Table(m.lookups) {
                        TableColumn("Time") { Text(Fmt.stamp($0.date)) }.width(90)
                        TableColumn("Resolver") { Text($0.result.server) }.width(130)
                        TableColumn("Name") { Text($0.result.name) }.width(min: 120)
                        TableColumn("Status") { l in HStack(spacing: 6) { Dot(color: l.result.succeeded ? Theme.ok : Theme.bad); Text(l.result.status) } }.width(120)
                        TableColumn("Time taken") { Text($0.result.milliseconds.map(Fmt.ms) ?? "—") }.width(80)
                        TableColumn("Answer") { Text($0.result.answers.joined(separator: ", ").orDash).foregroundStyle(Theme.text2) }.width(min: 140)
                    }.dataTable()
                default:
                    HStack {
                        Picker("", selection: $family) { Text("IPv4").tag(0); Text("IPv6").tag(1); Text("All").tag(2) }.pickerStyle(.segmented).labelsHidden().fixedSize()
                        Text("Default gateway \(m.primary.router.orDash) on \(m.primaryName). " + split).font(Theme.small).foregroundStyle(Theme.text2)
                    }.controlSize(.small).padding(.bottom, 6)
                    RouteTableView(routes: m.routes.filter { family == 2 || $0.isIPv6 == (family == 1) })
                    Note(text: "ARP, NDP and cloned host entries are left out. Use Tools to list them.").padding(.vertical, 8)
                }
            }.padding(.horizontal, 20)
        }
        .loadsHistory(series.map(\.key), scope)
    }

    private var split: String {
        guard let t = monitor.vpn.tunnelInterface else { return "No VPN tunnel." }
        let r = monitor.routes.filter { $0.interface == t && !$0.isIPv6 }
        return r.contains(where: \.isDefault) ? "All IPv4 traffic defaults to the tunnel." : "Split tunnel: \(r.count) IPv4 routes use \(t)."
    }

    @ViewBuilder private func latest(_ r: Resolver) -> some View {
        if let l = monitor.lookups.first(where: { r.servers.contains($0.result.server) }), !r.isScoped {
            HStack(spacing: 6) { Dot(color: l.result.succeeded ? Theme.ok : Theme.bad); Text(l.result.milliseconds.map(Fmt.ms) ?? l.result.status) }
        } else { Text("Not probed").foregroundStyle(Theme.text3) }
    }
}
