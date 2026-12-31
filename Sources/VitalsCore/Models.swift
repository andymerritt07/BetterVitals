import Foundation

/// A metric together with the reason it may be missing. The UI only shows a number for `.value`;
/// every other case is rendered as an explicit explanation.
public enum Reading<T: Sendable>: Sendable {
    case pending
    case value(T, at: Date)
    /// The source works but currently has nothing to report.
    case unavailable(String)
    /// macOS withholds this until the user grants a permission or privilege.
    case restricted(String)
    /// No supported API exposes this on the running system.
    case unsupported(String)

    public var value: T? { if case .value(let v, _) = self { v } else { nil } }
    public var date: Date? { if case .value(_, let d) = self { d } else { nil } }

    public func map<U: Sendable>(_ f: (T) -> U) -> Reading<U> {
        switch self {
        case .pending: .pending
        case .value(let v, let d): .value(f(v), at: d)
        case .unavailable(let r): .unavailable(r)
        case .restricted(let r): .restricted(r)
        case .unsupported(let r): .unsupported(r)
        }
    }
}

/// One point in a time series. `v` is NaN when a probe was sent and nothing came back.
public struct Sample: Sendable, Equatable {
    public var t: Double, v: Double, lo: Double, hi: Double
    public init(t: Double, v: Double, lo: Double? = nil, hi: Double? = nil) {
        self.t = t; self.v = v; self.lo = lo ?? v; self.hi = hi ?? v
    }
    public var isLost: Bool { v.isNaN }
}

public enum Lane: String, CaseIterable, Codable, Sendable, Identifiable {
    case wifi, gateway, internet, vpn, dns, cpu, memory, disk
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .wifi: "Wi-Fi"; case .gateway: "Gateway"; case .internet: "Internet"
        case .vpn: "GlobalProtect"; case .dns: "DNS"
        case .cpu: "CPU"; case .memory: "Memory"; case .disk: "Disk"
        }
    }
}

public enum LaneState: Int, Codable, Sendable {
    case noData = 0, ok = 1, degraded = 2, failed = 3, inactive = 4
    public var title: String {
        switch self {
        case .noData: "No data"; case .ok: "OK"; case .degraded: "Degraded"
        case .failed: "Failed"; case .inactive: "Not in use"
        }
    }
}

public struct LaneTransition: Sendable, Equatable {
    public var lane: Lane, t: Double, state: LaneState
    public init(lane: Lane, t: Double, state: LaneState) { self.lane = lane; self.t = t; self.state = state }
}

public enum EventCategory: String, CaseIterable, Codable, Sendable, Identifiable {
    case wifi, gateway, internet, vpn, dns, target, interface, routing, cpu, memory, disk, system
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .wifi: "Wi-Fi"; case .gateway: "Gateway"; case .internet: "Internet"; case .vpn: "GlobalProtect"
        case .dns: "DNS"; case .target: "Target"; case .interface: "Interface"; case .routing: "Routing"
        case .cpu: "CPU"; case .memory: "Memory"; case .disk: "Disk"; case .system: "System"
        }
    }
}

public enum EventState: String, CaseIterable, Codable, Sendable { case ok, info, warning, failure }

public enum EventKind: String, CaseIterable, Codable, Sendable {
    case wifiAssociated, wifiDisassociated, wifiRoam, wifiChannel, wifiSignalLow, wifiSignalRecovered
    case probeDown, probeRestored, latencySpike
    case vpnConnected, vpnDisconnected, vpnDropped, vpnRestored, vpnRetryFailed, vpnService
    case dnsFailed, dnsRestored, dnsConfig
    case interfaceUp, interfaceDown, addressChanged, routeChanged
    case cpuHigh, cpuNormal, memoryPressure, memoryNormal, diskLow, diskSpaceOK, diskSlow, thermal, thermalNormal
    case powerSource, sleep, wake, monitoringPaused, monitoringResumed, monitoringStarted

    public var title: String {
        switch self {
        case .wifiAssociated: "Wi-Fi associated"; case .wifiDisassociated: "Wi-Fi disconnected"
        case .wifiRoam: "Wi-Fi roam"; case .wifiChannel: "Wi-Fi channel change"
        case .wifiSignalLow: "Low Wi-Fi signal"; case .wifiSignalRecovered: "Wi-Fi signal recovered"
        case .probeDown: "Target unreachable"; case .probeRestored: "Target restored"; case .latencySpike: "Latency spike"
        case .vpnConnected: "VPN connected"; case .vpnDisconnected: "VPN disconnected by user or client"
        case .vpnDropped: "VPN dropped"; case .vpnRestored: "VPN restored"; case .vpnRetryFailed: "VPN retry failed"
        case .vpnService: "VPN service change"; case .dnsFailed: "DNS lookups failing"; case .dnsRestored: "DNS restored"
        case .dnsConfig: "Resolver change"; case .interfaceUp: "Interface up"; case .interfaceDown: "Interface down"
        case .addressChanged: "Address change"; case .routeChanged: "Route change"
        case .cpuHigh: "Sustained high CPU"; case .cpuNormal: "CPU back to normal"
        case .memoryPressure: "Memory pressure"; case .memoryNormal: "Memory pressure cleared"
        case .diskLow: "Low disk space"; case .diskSpaceOK: "Disk space recovered"; case .diskSlow: "Slow disk I/O"
        case .thermal: "Thermal throttling"; case .thermalNormal: "Thermal state normal"
        case .powerSource: "Power source change"; case .sleep: "Sleep"; case .wake: "Wake"
        case .monitoringPaused: "Monitoring paused"; case .monitoringResumed: "Monitoring resumed"
        case .monitoringStarted: "Monitoring started"
        }
    }
}

public struct NetEvent: Identifiable, Sendable, Codable, Equatable {
    public var id: Int64
    public var date: Date
    public var category: EventCategory
    public var kind: EventKind
    public var state: EventState
    public var interface: String
    public var title: String
    public var detail: String
    /// Where the observation came from, e.g. "ICMP probe" or "GlobalProtect log".
    public var source: String

    public init(id: Int64 = 0, date: Date = .now, category: EventCategory, kind: EventKind, state: EventState,
                interface: String = "", title: String, detail: String = "", source: String) {
        self.id = id; self.date = date; self.category = category; self.kind = kind; self.state = state
        self.interface = interface; self.title = title; self.detail = detail; self.source = source
    }
}

// MARK: - Probe targets

public struct ProbeTarget: Codable, Sendable, Identifiable, Hashable {
    public enum Role: String, Codable, Sendable, CaseIterable { case gateway, internet, vpn, custom }
    public enum Method: String, Codable, Sendable, CaseIterable { case icmp, tcp }
    public var id: String
    public var name: String
    public var role: Role
    /// The address follows the system: the default gateway, or the first resolver pushed by the VPN.
    public var automatic: Bool
    public var host: String
    public var method: Method
    public var port: Int
    public var enabled: Bool
    public init(id: String = UUID().uuidString, name: String, role: Role, automatic: Bool = false, host: String = "",
                method: Method = .icmp, port: Int = 443, enabled: Bool = true) {
        self.id = id; self.name = name; self.role = role; self.automatic = automatic; self.host = host
        self.method = method; self.port = port; self.enabled = enabled
    }
    public var seriesKey: String { "probe.\(id)" }
    public static let defaults: [ProbeTarget] = [
        .init(id: "gateway", name: "Gateway", role: .gateway, automatic: true),
        .init(id: "internet", name: "Internet", role: .internet, host: "1.1.1.1"),
        .init(id: "vpn", name: "VPN target", role: .vpn, automatic: true),
    ]
}

// MARK: - Preferences

public struct AlertRule: Codable, Sendable, Identifiable, Hashable {
    public var kind: EventKind
    public var enabled: Bool
    public var id: String { kind.rawValue }
    public init(kind: EventKind, enabled: Bool) { self.kind = kind; self.enabled = enabled }
    public static let defaults: [AlertRule] = [
        .init(kind: .vpnDropped, enabled: true), .init(kind: .vpnRestored, enabled: false),
        .init(kind: .probeDown, enabled: true), .init(kind: .probeRestored, enabled: false),
        .init(kind: .latencySpike, enabled: false), .init(kind: .dnsFailed, enabled: true),
        .init(kind: .wifiDisassociated, enabled: true), .init(kind: .wifiSignalLow, enabled: false),
        .init(kind: .wifiRoam, enabled: false), .init(kind: .cpuHigh, enabled: false),
        .init(kind: .memoryPressure, enabled: false), .init(kind: .diskLow, enabled: true),
        .init(kind: .thermal, enabled: true),
    ]
}

public struct Preferences: Codable, Sendable, Equatable {
    public var wifiInterval = 2.0
    public var interfaceInterval = 2.0
    public var probeInterval = 2.0
    public var dnsInterval = 15.0
    public var systemInterval = 2.0
    public var processInterval = 4.0
    public var batteryMultiplier = 2.0
    public var rawRetentionDays = 3
    public var rollupRetentionDays = 90
    public var eventRetentionDays = 90
    public var targets = ProbeTarget.defaults
    public var dnsProbeName = "apple.com"
    public var rssiLow = -70.0
    public var spikeFactor = 3.0
    public var spikeFloorMs = 50.0
    public var failuresToDown = 3
    public var cpuHighPercent = 90.0
    public var cpuHighSeconds = 60.0
    public var diskLowGB = 20.0
    public var diskSlowMs = 100.0
    public var alertsEnabled = false
    public var alertCooldown = 120.0
    public var alertRules = AlertRule.defaults
    public var showMenuBar = true
    public var menuBarNetwork = true
    public var menuBarSystem = true
    public var menuBarThroughput = true
    public var showFloatingStrip = false
    public var maskBSSID = false
    public init() {}

    /// Overlays stored values on the defaults, so settings survive versions that add fields.
    public static func decode(_ data: Data?) -> Preferences {
        guard let data, let stored = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let base = try? JSONEncoder().encode(Preferences()),
              var merged = try? JSONSerialization.jsonObject(with: base) as? [String: Any] else { return .init() }
        merged.merge(stored) { _, new in new }
        guard let out = try? JSONSerialization.data(withJSONObject: merged) else { return .init() }
        return (try? JSONDecoder().decode(Preferences.self, from: out)) ?? .init()
    }
}
