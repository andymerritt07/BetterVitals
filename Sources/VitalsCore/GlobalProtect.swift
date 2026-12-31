import Foundation

public struct GPLogEntry: Sendable, Equatable {
    public var date: Date
    public var level: String
    public var message: String
}

/// What the client's own event log says about the current or most recent session.
public struct GPSession: Sendable, Equatable {
    public init() {}
    public var gateway: String?
    public var transport: String?
    public var portal: String?
    public var connectMethod: String?
    public var connectedAt: Date?
    public var lastChange: Date?
    public var connected = false
}

public struct VPNSnapshot: Sendable, Equatable {
    public init() {}
    public var clientVersion: String?
    public var serviceRunning = false
    public var connected = false
    public var tunnelInterface: String?
    public var assignedIP: String?
    public var portal: String?
    public var dnsServers: [String] = []
    public var searchDomains: [String] = []
    public var splitTunnel: String?
    public var logReadable = false
    public var installed: Bool { clientVersion != nil }
}

public enum GlobalProtect {
    public static let appPath = "/Applications/GlobalProtect.app"
    public static let logDirectory = "/Library/Logs/PaloAltoNetworks/GlobalProtect"
    public static let eventLog = logDirectory + "/pan_gp_event.log"
    static let settingsPlist = "/Library/Preferences/com.paloaltonetworks.GlobalProtect.settings.plist"
    static let service = "State:/Network/Service/gpd.pan"
    public static let logSource = "GlobalProtect log"

    public static var logFiles: [String] {
        [eventLog, logDirectory + "/PanGPS.log",
         NSHomeDirectory() + "/Library/Logs/PaloAltoNetworks/GlobalProtect/PanGPA.log"]
            .filter { FileManager.default.isReadableFile(atPath: $0) }
    }

    /// Connection state is taken from what the client has installed in the system: its `gpd.pan` network service plus a
    /// tunnel interface holding an address. The client's settings file has a status key too, but it is not kept current.
    public static func snapshot(config: ConfigStore, interfaces: [InterfaceInfo], routes: [Route]) -> VPNSnapshot {
        var s = VPNSnapshot()
        s.clientVersion = Bundle(path: appPath)?.infoDictionary?["CFBundleShortVersionString"] as? String
        s.logReadable = FileManager.default.isReadableFile(atPath: eventLog)
        guard s.installed else { return s }
        s.serviceRunning = processRunning("PanGPS")

        let root = (NSDictionary(contentsOfFile: settingsPlist)?["Palo Alto Networks"] as? [String: Any])?["GlobalProtect"] as? [String: Any]
        let agent = root?["PanGPS"] as? [String: Any]
        s.portal = (root?["PanSetup"] as? [String: Any])?["Portal"] as? String
        s.splitTunnel = (root?["Settings"] as? [String: Any])?["split-tunnel-option"] as? String
        let preferred = Set((agent ?? [:]).filter { $0.key.hasPrefix("PreferredIP_") }.compactMap { $0.value as? String })

        guard config.dictionary(service + "/IPv4") != nil else { return s }
        let dns = config.dictionary(service + "/DNS")
        s.dnsServers = dns?["ServerAddresses"] as? [String] ?? []
        s.searchDomains = dns?["SearchDomains"] as? [String] ?? []
        let tunnels = interfaces.filter { $0.kind == .tunnel && $0.isUp && !$0.ipv4.isEmpty }
        let tunnel = tunnels.first { !preferred.isDisjoint(with: $0.ipv4) }
            ?? s.dnsServers.lazy.compactMap { d in
                RouteTable.egress(for: d, in: routes).flatMap { r in tunnels.first { $0.name == r.interface } }
            }.first
        s.tunnelInterface = tunnel?.name
        s.assignedIP = tunnel?.ipv4.first
        s.connected = tunnel != nil
        return s
    }

    /// Uses the kernel process list because libproc hides the names of root-owned processes.
    static func processRunning(_ name: String) -> Bool {
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var len = 0
        guard sysctl(&mib, 3, nil, &len, nil, 0) == 0 else { return false }
        let stride = MemoryLayout<kinfo_proc>.stride
        var list = [kinfo_proc](repeating: kinfo_proc(), count: len / stride + 32)
        len = list.count * stride
        guard sysctl(&mib, 3, &list, &len, nil, 0) == 0 else { return false }
        return list.prefix(len / stride).contains { p in
            withUnsafeBytes(of: p.kp_proc.p_comm) { $0.prefix { $0 != 0 }.elementsEqual(name.utf8) }
        }
    }

    // MARK: Event log

    /// `12/31/2026 08:05:56:026 [Info ]: IPSec tunnel creation finished with Gateway vpn.example.com.`
    static func parse(_ line: Substring, calendar: Calendar = .current) -> GPLogEntry? {
        guard line.count > 32, let open = line.firstIndex(of: "["), let close = line.firstIndex(of: "]"), open < close else { return nil }
        let n = line[..<open].split { !$0.isNumber }.compactMap { Int($0) }
        guard n.count == 7 else { return nil }
        let c = DateComponents(year: n[2], month: n[0], day: n[1], hour: n[3], minute: n[4], second: n[5], nanosecond: n[6] * 1_000_000)
        guard let date = calendar.date(from: c) else { return nil }
        return GPLogEntry(date: date, level: line[line.index(after: open)..<close].trimmingCharacters(in: .whitespaces),
                          message: line[line.index(after: close)...].trimmingCharacters(in: CharacterSet(charactersIn: ": \r")))
    }

    public static func parseLog(_ text: String) -> [GPLogEntry] {
        text.split(separator: "\n").compactMap { parse($0) }
    }

    /// Turns client log lines into events. `session` carries context between incremental reads.
    public static func interpret(_ entries: [GPLogEntry], session: inout GPSession, userDisconnect: inout Date?) -> [NetEvent] {
        var out: [NetEvent] = []
        func after(_ m: String, _ marker: String) -> String? {
            m.range(of: marker).map { m[$0.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: ". ")) }
        }
        for e in entries {
            let m = e.message
            func emit(_ k: EventKind, _ s: EventState, _ title: String, _ detail: String) {
                out.append(NetEvent(date: e.date, category: .vpn, kind: k, state: s, title: title, detail: detail, source: logSource))
            }
            if let gw = after(m, "tunnel creation finished with Gateway ") {
                session.transport = String(m.prefix { $0 != " " })
                session.gateway = gw
                session.connected = true
                session.connectedAt = e.date
                session.lastChange = e.date
                emit(.vpnConnected, .ok, "VPN connected", "\(session.transport!) tunnel to \(gw)")
            } else if m.hasPrefix("User disconnecting tunnel") {
                userDisconnect = e.date
            } else if let reason = after(m, "Tunnel is down due to ") {
                session.connected = false
                session.lastChange = e.date
                let byUser = userDisconnect.map { e.date.timeIntervalSince($0) < 5 } ?? false
                if reason == "disconnection" {
                    emit(.vpnDisconnected, .info, byUser ? "VPN disconnected by user" : "VPN disconnected",
                         byUser ? "User disconnect logged by client" : "Client logged a disconnection with no user action")
                } else { emit(.vpnDropped, .failure, "VPN tunnel dropped", "Client reason: \(reason)") }
                userDisconnect = nil
            } else if m.hasPrefix("Tunnel is restored") {
                session.connected = true
                session.lastChange = e.date
                emit(.vpnRestored, .ok, "VPN tunnel restored", session.gateway.map { "Gateway \($0)" } ?? "")
            } else if m.hasPrefix("Retry connect failed") || m.hasPrefix("Tunnel retry done: failed") {
                emit(.vpnRetryFailed, .warning, "VPN retry failed", m)
            } else if m.hasPrefix("GlobalProtect service started") || m.hasPrefix("GlobalProtect service stopped") {
                if m.contains("stopped") { session.connected = false; session.lastChange = e.date }
                emit(.vpnService, .info, m.contains("started") ? "GlobalProtect service started" : "GlobalProtect service stopped", m)
            } else if let p = after(m, "Portal login completed with address ") {
                session.portal = String(p.prefix { $0 != " " })
            } else if let c = after(m, "Connect method is ") { session.connectMethod = c }
        }
        return out
    }

    public static func laneState(for k: EventKind) -> LaneState? {
        switch k {
        case .vpnConnected, .vpnRestored: .ok
        case .vpnDropped: .failed
        case .vpnDisconnected: .inactive
        default: nil
        }
    }
}

/// Follows an append-only log, coping with rotation and truncation.
public struct LogTail: Sendable {
    public let path: String
    private var offset: UInt64 = 0
    private var inode: UInt64 = 0
    private var partial = Data()
    public init(path: String) { self.path = path }

    /// Complete lines added since the last call, or nil when nothing changed.
    public mutating func readNew() -> String? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: path), let size = (a[.size] as? NSNumber)?.uint64Value else { return nil }
        let node = (a[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        if node != inode || size < offset { offset = 0; inode = node; partial = Data() }
        guard size > offset, let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        try? h.seek(toOffset: offset)
        guard let data = try? h.readToEnd(), !data.isEmpty else { return nil }
        offset += UInt64(data.count)
        partial += data
        guard let nl = partial.lastIndex(of: 10) else { return nil }
        let text = String(decoding: partial[...nl], as: UTF8.self)
        partial = Data(partial[(nl + 1)...])
        return text
    }

    public static func tail(_ path: String, bytes: UInt64 = 300_000) -> [String] {
        guard let h = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > bytes ? size - bytes : 0)
        let lines = String(decoding: (try? h.readToEnd()) ?? Data(), as: UTF8.self).split(separator: "\n").map(String.init)
        return size > bytes ? Array(lines.dropFirst()) : lines
    }
}
