import AppKit
import CoreLocation
import CoreWLAN
import Observation
import VitalsCore

struct TargetStatus {
    var address: String?
    var milliseconds: Double?
    var failure: String?
    var date: Date?
    var isDown = false
    /// Why the target is not being probed, for example because the VPN is not connected.
    var idle: String?
}

struct Rate: Equatable { var rx = 0.0, tx = 0.0, rxPackets = 0.0, txPackets = 0.0, date = Date.now }

struct LookupRecord: Identifiable { let id: Int; let date: Date; let result: DNSResult }

/// Owns every collector and publishes current state. Collection runs off the main actor; only results land here.
@Observable final class Monitor {
    // Current state
    private(set) var wifi: Reading<WiFiSnapshot> = .pending
    private(set) var mcs: Reading<Int> = .pending
    private(set) var interfaces: [InterfaceInfo] = []
    private(set) var rates: [String: Rate] = [:]
    private(set) var primary = PrimaryNetwork()
    private(set) var routes: [Route] = []
    private(set) var resolvers: [Resolver] = []
    private(set) var dnsServers: [String] = []
    private(set) var vpn = VPNSnapshot()
    private(set) var session = GPSession()
    private(set) var targets: [String: TargetStatus] = [:]
    private(set) var lookups: [LookupRecord] = []
    private(set) var system: SystemSnapshot?
    private(set) var volumes: [Volume] = []
    private(set) var power = PowerInfo()
    private(set) var processes: [ProcessRow] = []
    private(set) var processDate: Date?
    private(set) var lanes: [Lane: LaneState] = [:]
    private(set) var recentEvents: [NetEvent] = []
    private(set) var eventRevision = 0
    private(set) var networks: [ScannedNetwork] = []
    private(set) var scanDate: Date?
    private(set) var interfaceDetails: [String: InterfaceDetail] = [:]
    private(set) var interfaceChecks: [String: (results: InterfaceChecks.Results, date: Date)] = [:]
    private(set) var checking: String?
    private(set) var systemInfo: [InfoSection] = []
    private(set) var healthFacts = HealthFacts()
    private(set) var systemInfoDate: Date?
    private(set) var isLoadingSystem = false
    @ObservationIgnored private var rescan = false
    private(set) var scanError: String?
    private(set) var isScanning = false
    /// Right edge of live charts. Stands still while monitoring is paused.
    private(set) var clock = Date.now.timeIntervalSince1970
    private(set) var isPaused = false
    private(set) var locationStatus = CLAuthorizationStatus.notDetermined

    var prefs: Preferences {
        didSet {
            guard prefs != oldValue else { return }
            UserDefaults.standard.set(try? JSONEncoder().encode(prefs), forKey: "prefs")
            if prefs.targets != oldValue.targets { targets = [:]; outages = [:]; spikes = [:] }
            onPreferencesChanged?()
        }
    }

    let store: Store
    let alerts = Alerts()
    var onPreferencesChanged: (() -> Void)?

    // Not observed: bookkeeping
    @ObservationIgnored private var buffers: [String: SeriesBuffer] = [:]
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var config: ConfigStore!
    @ObservationIgnored private var configDebounce: Task<Void, Never>?
    @ObservationIgnored private var gpTail = LogTail(path: GlobalProtect.eventLog)
    @ObservationIgnored private var gpUserDisconnect: Date?
    @ObservationIgnored private var lastCounters: [String: InterfaceCounters] = [:]
    @ObservationIgnored private var lastCounterTime = 0.0
    @ObservationIgnored private var outages: [String: OutageDetector] = [:]
    @ObservationIgnored private var spikes: [String: SpikeDetector] = [:]
    @ObservationIgnored private var dnsOutage = OutageDetector()
    @ObservationIgnored private var signal = HoldDetector()
    @ObservationIgnored private var cpuHold = HoldDetector()
    @ObservationIgnored private var diskHold = HoldDetector()
    @ObservationIgnored private var spaceHold = HoldDetector()
    @ObservationIgnored private var lastPressure: MemoryUsage.Pressure?
    @ObservationIgnored private var lastThermalHot = false
    @ObservationIgnored private var configLoaded = false
    @ObservationIgnored private var asleep = false
    @ObservationIgnored private var lookupID = 0
    @ObservationIgnored private let sampler = SystemSampler()
    @ObservationIgnored private let processSampler = ProcessSampler()
    @ObservationIgnored private let location = LocationGate()
    @ObservationIgnored private let wifiEvents = WiFiEvents()

    init(storage: URL = Store.defaultURL) throws {
        prefs = Preferences.decode(UserDefaults.standard.data(forKey: "prefs"))
        store = try Store(url: storage)
    }

    // MARK: Lifecycle

    func start() {
        config = ConfigStore { [weak self] in Task { @MainActor in self?.scheduleConfigRefresh() } }
        location.onChange = { [weak self] s in
            guard let self else { return }
            let had = locationStatus == .authorizedAlways
            locationStatus = s
            // A scan taken before access was granted has no names, so replace it.
            if !had, s == .authorizedAlways, scanDate != nil || isScanning { rescan = true; Task { await self.scan() } }
        }
        locationStatus = location.status
        wifiEvents.onRoam = { [weak self] in self?.hiddenRoam() }
        wifiEvents.start()

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.willSleep() }
        }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didWake() }
        }
        Task {
            await preload()
            emit(.system, .monitoringStarted, .info, "Monitoring started", "", source: "BetterVitals")
            run()
        }
    }

    private func preload() async {
        let now = Date.now.timeIntervalSince1970
        // Whatever happened after the last write was not observed, so the timeline must not show it as healthy.
        if let alive = await store.meta("alive") {
            for l in Lane.allCases where l != .vpn { await store.record(.init(lane: l, t: alive, state: .noData)) }
        }
        for k in await store.seriesKeys() {
            let s = await store.rawSamples(k, from: now - SeriesBuffer.span, to: now)
            if !s.isEmpty { buffer(k).preload(s) }
        }
        recentEvents = await store.events(from: now - 86400, to: now, limit: 300)
    }

    private func run() {
        guard tasks.isEmpty else { return }
        lastCounterTime = 0
        tasks = [
            loop({ 30 }) { [weak self] in await self?.refreshConfig() },
            loop({ [weak self] in self?.prefs.wifiInterval ?? 5 }) { [weak self] in await self?.sampleWiFi() },
            loop({ [weak self] in self?.prefs.interfaceInterval ?? 5 }) { [weak self] in await self?.sampleInterfaces() },
            loop({ [weak self] in self?.prefs.probeInterval ?? 5 }) { [weak self] in await self?.sampleTargets() },
            loop({ [weak self] in self?.prefs.dnsInterval ?? 30 }) { [weak self] in await self?.sampleDNS() },
            loop({ [weak self] in self?.prefs.systemInterval ?? 5 }) { [weak self] in await self?.sampleSystem() },
            loop({ 5 }) { [weak self] in await self?.readGPLog() },
            loop({ 15 }) { [weak self] in await self?.store.flush() },
            loop({ 300 }) { [weak self] in await self?.maintain() },
        ]
    }

    private func loop(_ interval: @escaping () -> Double, _ body: @escaping () async -> Void) -> Task<Void, Never> {
        Task { [weak self] in
            while !Task.isCancelled {
                let start = ContinuousClock.now
                await body()
                guard let self else { return }
                let every = interval() * (self.power.onBattery ? self.prefs.batteryMultiplier : 1)
                let left = Duration.seconds(every) - (ContinuousClock.now - start)
                // Tolerance lets macOS coalesce wakeups.
                try? await Task.sleep(for: max(left, .milliseconds(200)), tolerance: .seconds(every * 0.1))
            }
        }
    }

    private func halt() {
        tasks.forEach { $0.cancel() }
        tasks = []
        lastCounters = [:]
        for l in Lane.allCases where l != .vpn { setLane(l, .noData) }
        Task { await store.flush(); await sampler.reset() }
    }

    func togglePause() {
        isPaused.toggle()
        if isPaused {
            halt()
            emit(.system, .monitoringPaused, .info, "Monitoring paused", "Paused by user", source: "BetterVitals")
        } else {
            emit(.system, .monitoringResumed, .info, "Monitoring resumed", "", source: "BetterVitals")
            run()
        }
    }

    private func willSleep() {
        asleep = true
        emit(.system, .sleep, .info, "Mac going to sleep", "Collection stops until wake", source: "NSWorkspace")
        if !isPaused { halt() }
    }

    private func didWake() {
        guard asleep else { return }
        asleep = false
        emit(.system, .wake, .info, "Mac woke", "", source: "NSWorkspace")
        outages = [:]; dnsOutage = OutageDetector(); spikes = [:]
        guard !isPaused else { return }
        Task {   // give interfaces a moment to come back before judging them
            try? await Task.sleep(for: .seconds(3))
            if !isPaused, !asleep { run() }
        }
    }

    func shutdown() async {
        tasks.forEach { $0.cancel() }
        await store.flush()
    }

    private func maintain() async {
        await store.maintain(rawDays: prefs.rawRetentionDays, rollupDays: prefs.rollupRetentionDays, eventDays: prefs.eventRetentionDays)
    }

    func eraseHistory() async {
        await store.eraseAll()
        buffers = [:]; recentEvents = []; lanes = [:]; eventRevision += 1
    }

    // MARK: Recording

    func buffer(_ key: String) -> SeriesBuffer {
        if let b = buffers[key] { return b }
        let b = SeriesBuffer()
        buffers[key] = b
        return b
    }

    private func record(_ values: [(String, Double)], at t: Double) {
        for (k, v) in values { buffer(k).append(Sample(t: t, v: v)) }
        let batch = values.map { Metric($0.0, t, $0.1) }
        Task { await store.append(batch) }
    }

    private func emit(_ c: EventCategory, _ k: EventKind, _ s: EventState, _ title: String, _ detail: String,
                      interface: String = "", at: Date = .now, source: String) {
        publish([NetEvent(date: at, category: c, kind: k, state: s, interface: interface, title: title, detail: detail, source: source)])
    }

    private func publish(_ events: [NetEvent]) {
        Task {
            var added: [NetEvent] = []
            for e in events { if let stored = await store.insert(e) { added.append(stored) } }
            guard !added.isEmpty else { return }
            let cutoff = Date.now.addingTimeInterval(-86400)
            recentEvents = Array((added.filter { $0.date > cutoff } + recentEvents).sorted { ($0.date, $0.id) > ($1.date, $1.id) }.prefix(300))
            eventRevision += 1
            for e in added where Date.now.timeIntervalSince(e.date) < 60 { alerts.consider(e, prefs: prefs) }
        }
    }

    private func setLane(_ l: Lane, _ s: LaneState, at t: Double = Date.now.timeIntervalSince1970) {
        guard lanes[l] != s else { return }
        lanes[l] = s
        Task { await store.record(.init(lane: l, t: t, state: s)) }
    }

    // MARK: Configuration

    private func scheduleConfigRefresh() {
        guard !isPaused, !asleep else { return }
        configDebounce?.cancel()
        configDebounce = Task {
            try? await Task.sleep(for: .milliseconds(700))
            if !Task.isCancelled { await refreshConfig() }
        }
    }

    private func refreshConfig() async {
        let store = config!
        async let res = ResolverConfig.read()
        let r = await Prober.offload { () -> ([InterfaceInfo], [Route], PrimaryNetwork, [String], VPNSnapshot, PowerInfo, [Volume]) in
            let i = Interfaces.all(), t = RouteTable.read()
            return (i, t, store.primary(), store.activeDNSServers(),
                    GlobalProtect.snapshot(config: store, interfaces: i, routes: t), Machine.power(), Machine.volumes())
        }
        let parsed = await res
        guard !Task.isCancelled else { return }
        if configLoaded { diffConfig(r.0, r.1, r.2, r.3, r.4, r.5) }
        configLoaded = true
        interfaces = r.0; routes = r.1; primary = r.2; dnsServers = r.3; vpn = r.4; power = r.5; volumes = r.6
        if !parsed.isEmpty { resolvers = parsed }

        if !vpn.installed { setLane(.vpn, .inactive) }
        else if !vpn.logReadable { setLane(.vpn, vpn.connected ? .ok : .inactive) }
        checkSpace()
    }

    private func diffConfig(_ i: [InterfaceInfo], _ t: [Route], _ p: PrimaryNetwork, _ d: [String], _ v: VPNSnapshot, _ pw: PowerInfo) {
        let sc = "SystemConfiguration"
        let old = Dictionary(uniqueKeysWithValues: interfaces.map { ($0.name, $0) })
        for n in i where n.kind != .peer && n.kind != .loopback {
            guard let o = old[n.name] else {
                if n.isActive { emit(.interface, .interfaceUp, .info, "\(n.name) appeared", n.ipv4.joined(separator: ", "), interface: n.name, source: sc) }
                continue
            }
            if o.isActive != n.isActive {
                emit(.interface, n.isActive ? .interfaceUp : .interfaceDown, n.isActive ? .ok : .warning,
                     n.isActive ? "\(n.displayName) up" : "\(n.displayName) down", n.ipv4.joined(separator: ", "), interface: n.name, source: sc)
            } else if o.ipv4 != n.ipv4 {
                emit(.interface, .addressChanged, .info, "IPv4 address changed",
                     "\(o.ipv4.joined(separator: ", ").orDash) → \(n.ipv4.joined(separator: ", ").orDash)", interface: n.name, source: sc)
            }
        }
        for o in interfaces where o.isActive && !i.contains(where: { $0.name == o.name }) {
            emit(.interface, .interfaceDown, .info, "\(o.name) removed", o.ipv4.joined(separator: ", "), interface: o.name, source: sc)
        }
        if primary.router != p.router || primary.interface != p.interface {
            emit(.routing, .routeChanged, p.router == nil ? .warning : .info, "Default gateway changed",
                 "\(primary.router.orDash) (\(primary.interface.orDash)) → \(p.router.orDash) (\(p.interface.orDash))",
                 interface: p.interface ?? "", source: sc)
        }
        // Host routes come and go constantly; only network routes are worth an event.
        func nets(_ r: [Route]) -> Set<String> { Set(r.filter { !$0.flags.contains("H") && !$0.isDefault }.map { "\($0.destination) via \($0.interface)" }) }
        let a = nets(routes), b = nets(t), added = b.subtracting(a).sorted(), removed = a.subtracting(b).sorted()
        if !added.isEmpty || !removed.isEmpty {
            func brief(_ l: [String]) -> String { l.prefix(3).joined(separator: ", ") + (l.count > 3 ? " and \(l.count - 3) more" : "") }
            let parts = [added.isEmpty ? nil : "Added \(brief(added))", removed.isEmpty ? nil : "Removed \(brief(removed))"].compactMap { $0 }
            emit(.routing, .routeChanged, .info, "Routes changed (+\(added.count) −\(removed.count))", parts.joined(separator: ". "), source: "Kernel routing table")
        }
        if dnsServers != d {
            emit(.dns, .dnsConfig, .info, "Resolvers changed",
                 "\(dnsServers.joined(separator: ", ").orDash) → \(d.joined(separator: ", ").orDash)", source: sc)
            dnsOutage = OutageDetector()
        }
        if vpn.connected != v.connected, !v.logReadable {
            emit(.vpn, v.connected ? .vpnConnected : .vpnDisconnected, v.connected ? .ok : .info,
                 v.connected ? "VPN connected" : "VPN disconnected", "Client log not readable; reason unknown", source: sc)
        }
        if power.onBattery != pw.onBattery {
            emit(.system, .powerSource, .info, pw.onBattery ? "Switched to battery" : "Switched to AC power", "", source: "IOKit")
        }
    }

    // MARK: Wi-Fi

    private func sampleWiFi() async {
        let s = await WiFi.sample()
        guard !Task.isCancelled else { return }
        let now = Date.now
        guard let s else { wifi = .unsupported("This Mac has no Wi-Fi interface"); setLane(.wifi, .inactive); return }
        let old = wifi.value
        wifi = .value(s, at: now)
        guard s.powerOn else {
            if old?.powerOn == true { emit(.wifi, .wifiDisassociated, .info, "Wi-Fi turned off", "", interface: s.interface, source: "CoreWLAN") }
            setLane(.wifi, .inactive)
            return
        }
        if let old {
            let name = s.ssid ?? "network name hidden"
            if old.associated != s.associated {
                s.associated
                    ? emit(.wifi, .wifiAssociated, .ok, "Wi-Fi associated", "\(name), channel \(s.channel), \(s.rssi) dBm", interface: s.interface, source: "CoreWLAN")
                    : emit(.wifi, .wifiDisassociated, .failure, "Wi-Fi disconnected", "Last signal \(old.rssi) dBm on channel \(old.channel)", interface: s.interface, source: "CoreWLAN")
            } else if s.associated {
                if let a = old.bssid, let b = s.bssid, a != b {
                    let same = old.ssid == s.ssid
                    emit(.wifi, .wifiRoam, .info, same ? "BSSID change" : "Network change",
                         "\(a) → \(b), \(old.rssi) → \(s.rssi) dBm", interface: s.interface, source: "CoreWLAN")
                } else if old.channel != s.channel {
                    emit(.wifi, .wifiChannel, .info, "Channel change",
                         "\(old.channel) → \(s.channel)" + (s.bssid == nil ? ". Could be a roam; BSSID needs Location permission" : ""),
                         interface: s.interface, source: "CoreWLAN")
                }
            }
        }
        guard s.associated else { setLane(.wifi, .failed); return }
        var v = [("wifi.rssi", Double(s.rssi)), ("wifi.tx", s.txRate)]
        if s.noise != 0 { v += [("wifi.noise", Double(s.noise)), ("wifi.snr", Double(s.rssi - s.noise))] }
        record(v, at: now.timeIntervalSince1970)

        let low = prefs.rssiLow, r = Double(s.rssi)
        switch signal.add(over: r < low, clear: r > low + 4, at: now, hold: 10) {
        case .raised: emit(.wifi, .wifiSignalLow, .warning, "Low Wi-Fi signal", "\(s.rssi) dBm, below \(Int(low)) dBm for 10 s", interface: s.interface, source: "CoreWLAN")
        case .cleared: emit(.wifi, .wifiSignalRecovered, .ok, "Wi-Fi signal recovered", "\(s.rssi) dBm", interface: s.interface, source: "CoreWLAN")
        case nil: break
        }
        setLane(.wifi, signal.isRaised ? .degraded : .ok)
    }

    /// CoreWLAN reports that the BSSID changed even when it will not reveal the addresses.
    private func hiddenRoam() {
        guard let w = wifi.value, w.associated, w.bssid == nil, !isPaused else { return }
        emit(.wifi, .wifiRoam, .info, "BSSID change", "Addresses hidden without Location permission", interface: w.interface, source: "CoreWLAN")
    }

    // MARK: On-demand detail

    func refreshDetail(_ name: String) async {
        let d = await InterfaceDetail.read(name)
        if !Task.isCancelled, interfaceDetails[name] != d { interfaceDetails[name] = d }
    }

    func checkInterface(_ i: InterfaceInfo) async {
        guard checking == nil else { return }
        checking = i.name
        defer { checking = nil }
        let d = await InterfaceDetail.read(i.name)
        interfaceDetails[i.name] = d
        interfaceChecks[i.name] = (await InterfaceChecks.probe(i, d), .now)
    }

    func interfaceFindings(_ i: InterfaceInfo) -> [Finding] {
        guard let d = interfaceDetails[i.name] else { return [] }
        return InterfaceChecks.evaluate(i, d, interfaceChecks[i.name]?.results, isPrimary: i.name == primary.interface)
    }

    func loadSystemInfo() async {
        guard !isLoadingSystem else { return }
        isLoadingSystem = true
        defer { isLoadingSystem = false }
        (systemInfo, healthFacts) = await SystemInfo.load()
        systemInfoDate = .now
    }

    var healthFindings: [Finding] {
        SystemHealth.run(healthFacts, snapshot: system, startup: volumes.first { $0.path == "/" }, lowDisk: prefs.diskLowGB, uptime: Machine.bootTime.map { Date.now.timeIntervalSince($0) })
    }

    func requestLocation() { location.request() }
    /// Asks once, the first time a screen needs network names. macOS remembers the answer.
    func requestLocationIfUndecided() { if locationStatus == .notDetermined { location.request() } }

    var wifiFindings: [Finding] {
        guard let w = wifi.value else { return [] }
        let gateway = prefs.targets.first { $0.role == .gateway && $0.enabled }.map { stats($0, window: 900) } ?? ProbeStats([])
        return WiFiDiagnosis.run(.init(link: w, networks: networks, gateway: gateway, rates: buffer("wifi.tx").window(clock - 900, clock).filter { !$0.isLost }.map(\.v),
                                       roams: recentEvents.count { $0.kind == .wifiRoam && $0.date > .now.addingTimeInterval(-86400) }, lowSignal: prefs.rssiLow))
    }

    func refreshMCS() async {
        guard let w = wifi.value, w.associated else { return }
        let v = await WiFi.mcsIndex(interface: w.interface)
        mcs = v.map { .value($0, at: .now) } ?? .unavailable("System Information did not report an MCS index")
    }

    func scan() async {
        guard !isScanning else { return }
        isScanning = true
        defer { isScanning = false }
        repeat {
            rescan = false
            switch await WiFi.scan() {
            case .success(let n): networks = ChannelAnalysis.tidy(n, link: wifi.value); scanDate = .now; scanError = nil
            case .failure(let e): scanError = e.description
            }
        } while rescan
    }

    // MARK: Interfaces

    private func sampleInterfaces() async {
        let c = await Prober.offload { Interfaces.counters() }
        guard !Task.isCancelled else { return }
        let t = Date.now.timeIntervalSince1970, dt = t - lastCounterTime
        defer { lastCounters = c.mapValues(\.counters); lastCounterTime = t }
        guard dt > 0.1, dt < 60, !lastCounters.isEmpty else { return }
        var next: [String: Rate] = [:], values: [(String, Double)] = []
        let active = Set(interfaces.filter(\.isActive).map(\.name))
        for (name, n) in c {
            guard let o = lastCounters[name], n.counters.rxBytes >= o.rxBytes, n.counters.txBytes >= o.txBytes else { continue }
            let k = n.counters
            next[name] = Rate(rx: Double(k.rxBytes - o.rxBytes) * 8 / dt, tx: Double(k.txBytes - o.txBytes) * 8 / dt,
                              rxPackets: Double(k.rxPackets &- o.rxPackets) / dt, txPackets: Double(k.txPackets &- o.txPackets) / dt)
            if active.contains(name) { values += [("if.\(name).rx", next[name]!.rx), ("if.\(name).tx", next[name]!.tx)] }
        }
        rates = next
        for i in interfaces.indices { if let n = c[interfaces[i].name] { interfaces[i].counters = n.counters } }
        record(values, at: t)
    }

    // MARK: Connectivity

    func address(of t: ProbeTarget) -> (String?, String?) {
        guard t.automatic else { return t.host.isEmpty ? (nil, "No address set") : (t.host, nil) }
        switch t.role {
        case .gateway: return primary.router.map { ($0, nil) } ?? (nil, "No default gateway")
        case .vpn:
            guard vpn.connected else { return (nil, vpn.installed ? "VPN not connected" : "GlobalProtect not installed") }
            return vpn.dnsServers.first.map { ($0, nil) } ?? (nil, "VPN pushed no resolver; set an address")
        default: return (nil, "No address set")
        }
    }

    private func sampleTargets() async {
        guard configLoaded else { return }
        let t0 = Date.now
        var jobs: [(ProbeTarget, String)] = []
        for t in prefs.targets where t.enabled {
            let (a, idle) = address(of: t)
            if let a { jobs.append((t, a)) } else {
                targets[t.id] = TargetStatus(idle: idle)
                outages[t.id] = nil
                switch t.role {
                case .gateway: setLane(.gateway, .failed)
                case .internet: setLane(.internet, .noData)
                default: break
                }
            }
        }
        let results = await withTaskGroup(of: (String, ProbeResult).self) { g in
            for (t, a) in jobs { g.addTask { (t.id, await Prober.probe(host: a, method: t.method, port: t.port)) } }
            var out: [String: ProbeResult] = [:]
            for await (id, r) in g { out[id] = r }
            return out
        }
        guard !Task.isCancelled else { return }
        clock = Date.now.timeIntervalSince1970
        var values: [(String, Double)] = []
        for (t, a) in jobs {
            guard let r = results[t.id] else { continue }
            values.append((t.seriesKey, r.milliseconds ?? .nan))
            if targets[t.id]?.address != nil, targets[t.id]?.address != r.address { outages[t.id] = nil; spikes[t.id] = nil }
            judge(t, address: a, r, at: t0)
        }
        record(values, at: t0.timeIntervalSince1970)
    }

    private func judge(_ t: ProbeTarget, address: String, _ r: ProbeResult, at: Date) {
        let cat: EventCategory = switch t.role { case .gateway: .gateway; case .internet: .internet; default: .target }
        let source = t.method == .icmp ? "ICMP probe" : "TCP probe"
        var d = outages[t.id] ?? OutageDetector()
        switch d.add(ok: r.milliseconds != nil, at: at, threshold: prefs.failuresToDown) {
        case .down(let since):
            emit(cat, .probeDown, .failure, "\(t.name) unreachable", "\(r.address): \(r.failure ?? "no reply"), \(prefs.failuresToDown) in a row", at: since, source: source)
        case .restored(_, let s):
            emit(cat, .probeRestored, .ok, "\(t.name) restored", "\(r.address) answered after \(Fmt.duration(s))", source: source)
        case nil: break
        }
        outages[t.id] = d
        if let ms = r.milliseconds {
            var s = spikes[t.id] ?? SpikeDetector()
            if let base = s.add(ms, at: at, factor: prefs.spikeFactor, floor: prefs.spikeFloorMs) {
                emit(cat, .latencySpike, .warning, "\(t.name) latency spike", "\(Fmt.ms(ms)) against a median of \(Fmt.ms(base))", at: at, source: source)
            }
            spikes[t.id] = s
        }
        targets[t.id] = TargetStatus(address: r.address, milliseconds: r.milliseconds, failure: r.failure, date: at, isDown: d.isDown)
        let state: LaneState = d.isDown ? .failed : r.milliseconds == nil ? .degraded : .ok
        if t.role == .gateway { setLane(.gateway, state, at: at.timeIntervalSince1970) }
        if t.role == .internet { setLane(.internet, state, at: at.timeIntervalSince1970) }
    }

    func stats(_ t: ProbeTarget, window: Double) -> ProbeStats {
        ProbeStats(buffer(t.seriesKey).window(clock - window, clock))
    }

    // MARK: DNS

    private func sampleDNS() async {
        guard configLoaded else { return }
        guard !dnsServers.isEmpty else { setLane(.dns, .noData); return }
        let name = prefs.dnsProbeName, servers = Array(dnsServers.prefix(4)), t0 = Date.now
        let results = await withTaskGroup(of: DNSResult.self) { g in
            for s in servers { g.addTask { await DNSClient.query(name: name, server: s) } }
            var out: [DNSResult] = []
            for await r in g { out.append(r) }
            return out.sorted { $0.server < $1.server }
        }
        guard !Task.isCancelled else { return }
        record(results.map { ("dns.\($0.server)", $0.milliseconds ?? .nan) }, at: t0.timeIntervalSince1970)
        for r in results { lookupID += 1; lookups.insert(LookupRecord(id: lookupID, date: t0, result: r), at: 0) }
        if lookups.count > 500 { lookups.removeLast(lookups.count - 500) }

        let ok = results.filter(\.succeeded).count
        switch dnsOutage.add(ok: ok > 0, at: t0, threshold: 2) {
        case .down(let since):
            emit(.dns, .dnsFailed, .failure, "DNS lookups failing", "\(name): " + results.map { "\($0.server) \($0.status)" }.joined(separator: ", "), at: since, source: "DNS probe")
        case .restored(_, let s): emit(.dns, .dnsRestored, .ok, "DNS restored", "\(name) resolved after \(Fmt.duration(s))", source: "DNS probe")
        case nil: break
        }
        setLane(.dns, dnsOutage.isDown ? .failed : ok < results.count ? .degraded : .ok, at: t0.timeIntervalSince1970)
    }

    // MARK: System

    private func sampleSystem() async {
        let s = await sampler.sample()
        guard !Task.isCancelled else { return }
        system = s
        let t = s.date.timeIntervalSince1970
        clock = max(clock, t)
        var v: [(String, Double)] = []
        if let c = s.cpu {
            v += [("cpu.total", c.total), ("cpu.system", c.system), ("cpu.load", c.load.first ?? 0)]
            switch cpuHold.add(over: c.total >= prefs.cpuHighPercent, clear: c.total < prefs.cpuHighPercent - 10, at: s.date, hold: prefs.cpuHighSeconds) {
            case .raised: emit(.cpu, .cpuHigh, .warning, "Sustained high CPU", "Above \(Int(prefs.cpuHighPercent))% for \(Fmt.duration(prefs.cpuHighSeconds))", source: "Kernel CPU ticks")
            case .cleared: emit(.cpu, .cpuNormal, .ok, "CPU back to normal", "\(Int(c.total))%", source: "Kernel CPU ticks")
            case nil: break
            }
            setLane(.cpu, cpuHold.isRaised ? .degraded : .ok)
        }
        if let g = s.gpu { v.append(("gpu", g)) }
        if let m = s.memory {
            v += [("mem.used", Double(m.used)), ("mem.compressed", Double(m.compressed)), ("mem.swap", Double(m.swapUsed)),
                  ("mem.swapin", m.swapInRate), ("mem.swapout", m.swapOutRate)]
            if m.pressure != lastPressure {
                let d = "\(Fmt.bytes(m.used)) of \(Fmt.bytes(m.total)) used, \(Fmt.bytes(m.swapUsed)) swap"
                switch m.pressure {
                case .normal: if lastPressure != nil { emit(.memory, .memoryNormal, .ok, "Memory pressure cleared", d, source: "Kernel memory status") }
                case .warning: emit(.memory, .memoryPressure, .warning, "Memory pressure: warning", d, source: "Kernel memory status")
                case .critical: emit(.memory, .memoryPressure, .failure, "Memory pressure: critical", d, source: "Kernel memory status")
                }
                lastPressure = m.pressure
            }
            setLane(.memory, m.pressure == .normal ? .ok : m.pressure == .warning ? .degraded : .failed)
        }
        let real = s.disks.filter { !$0.isVirtual }
        for d in real {
            v += [("disk.\(d.id).read", d.readRate), ("disk.\(d.id).write", d.writeRate)]
            if let l = d.readLatency { v.append(("disk.\(d.id).rlat", l)) }
            if let l = d.writeLatency { v.append(("disk.\(d.id).wlat", l)) }
        }
        let worst = real.flatMap { [$0.readLatency, $0.writeLatency] }.compactMap { $0 }.max() ?? 0
        switch diskHold.add(over: worst > prefs.diskSlowMs, clear: worst < prefs.diskSlowMs / 2, at: s.date, hold: 10) {
        case .raised: emit(.disk, .diskSlow, .warning, "Slow disk I/O", "Mean completion time \(Fmt.ms(worst)) for 10 s", source: "IOKit")
        default: break
        }
        setLane(.disk, diskHold.isRaised || spaceHold.isRaised ? .degraded : .ok)
        let hot = s.thermal == .serious || s.thermal == .critical
        if hot != lastThermalHot {
            lastThermalHot = hot
            emit(.system, hot ? .thermal : .thermalNormal, hot ? .warning : .ok, hot ? "Thermal state \(s.thermal.title.lowercased())" : "Thermal state normal",
                 hot ? "macOS may be limiting performance" : "", source: "ProcessInfo")
        }
        record(v, at: t)
    }

    private func checkSpace() {
        guard let root = volumes.first(where: { $0.path == "/" }) else { return }
        let gb = Double(root.available) / 1e9
        switch spaceHold.add(over: gb < prefs.diskLowGB, clear: gb > prefs.diskLowGB * 1.1, at: .now, hold: 0) {
        case .raised: emit(.disk, .diskLow, .warning, "Low disk space", "\(Fmt.bytes(UInt64(root.available))) available on \(root.name)", source: "File system")
        case .cleared: emit(.disk, .diskSpaceOK, .ok, "Disk space recovered", "\(Fmt.bytes(UInt64(root.available))) available", source: "File system")
        case nil: break
        }
    }

    /// Runs until the calling view disappears, so nothing is spent on processes nobody is looking at.
    func watchProcesses(network: Bool) async {
        while !Task.isCancelled {
            if !isPaused {
                let first = processes.isEmpty
                let r = await processSampler.sample(network: network)
                if Task.isCancelled { return }
                processes = r
                processDate = .now
                if first { try? await Task.sleep(for: .seconds(1)); continue }
            }
            try? await Task.sleep(for: .seconds(prefs.processInterval), tolerance: .milliseconds(300))
        }
    }

    // MARK: GlobalProtect log

    private func readGPLog() async {
        let current = gpTail
        let (next, entries) = await Prober.offload { () -> (LogTail, [GPLogEntry]) in
            var tail = current
            let t = tail.readNew()
            return (tail, t.map(GlobalProtect.parseLog) ?? [])
        }
        guard !Task.isCancelled else { return }
        gpTail = next
        guard !entries.isEmpty else { return }
        let ev = GlobalProtect.interpret(entries, session: &session, userDisconnect: &gpUserDisconnect)
        let cutoff = Date.now.addingTimeInterval(-Double(prefs.eventRetentionDays) * 86400)
        let keep = ev.filter { $0.date > cutoff }
        for e in keep { if let s = GlobalProtect.laneState(for: e.kind) { lanes[.vpn] = s; await store.record(.init(lane: .vpn, t: e.date.timeIntervalSince1970, state: s)) } }
        publish(keep)
        scheduleConfigRefresh()
    }
}

// MARK: - System hooks

final class LocationGate: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    var onChange: ((CLAuthorizationStatus) -> Void)?
    var status: CLAuthorizationStatus { manager.authorizationStatus }
    override init() { super.init(); manager.delegate = self }
    func request() {
        if status == .notDetermined { manager.requestWhenInUseAuthorization() }
        else { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices")!) }
    }
    nonisolated func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        let s = m.authorizationStatus
        Task { @MainActor in self.onChange?(s) }
    }
}

final class WiFiEvents: NSObject, CWEventDelegate {
    var onRoam: (() -> Void)?
    func start() {
        CWWiFiClient.shared().delegate = self
        try? CWWiFiClient.shared().startMonitoringEvent(with: .bssidDidChange)
    }
    nonisolated func bssidDidChangeForWiFiInterface(withName interfaceName: String) {
        Task { @MainActor in self.onRoam?() }
    }
}

extension ProcessInfo.ThermalState {
    var title: String {
        switch self { case .nominal: "Nominal"; case .fair: "Fair"; case .serious: "Serious"; case .critical: "Critical"; @unknown default: "Unknown" }
    }
}
