import Foundation

// MARK: - Detectors (pure, so they can be tested without a network)

/// Declares an outage after N consecutive failures and reports how long it lasted.
public struct OutageDetector: Sendable {
    public enum Change: Sendable, Equatable { case down(since: Date), restored(since: Date, seconds: Double) }
    private var streak = 0
    private var firstFailure: Date?
    public private(set) var isDown = false
    public init() {}

    public mutating func add(ok: Bool, at t: Date, threshold: Int) -> Change? {
        if ok {
            defer { streak = 0; firstFailure = nil; isDown = false }
            return isDown ? .restored(since: firstFailure ?? t, seconds: t.timeIntervalSince(firstFailure ?? t)) : nil
        }
        streak += 1
        if firstFailure == nil { firstFailure = t }
        guard !isDown, streak >= threshold else { return nil }
        isDown = true
        return .down(since: firstFailure!)
    }
}

/// Flags a sample far above the recent median. Returns the baseline it was compared with.
public struct SpikeDetector: Sendable {
    private var recent: [Double] = []
    private var quietUntil = Date.distantPast
    public init() {}

    public mutating func add(_ ms: Double, at t: Date, factor: Double, floor: Double) -> Double? {
        defer { recent.append(ms); if recent.count > 60 { recent.removeFirst() } }
        guard recent.count >= 15, t > quietUntil else { return nil }
        let base = recent.sorted()[recent.count / 2]
        guard ms > base * factor, ms > base + floor else { return nil }
        quietUntil = t.addingTimeInterval(30)
        return base
    }
}

/// Reports crossing a limit only after it has held for a while, and recovery with hysteresis.
public struct HoldDetector: Sendable {
    public enum Change: Sendable, Equatable { case raised, cleared }
    private var since: Date?
    public private(set) var isRaised = false
    public init() {}

    /// `over`: limit exceeded. `clear`: comfortably back inside it.
    public mutating func add(over: Bool, clear: Bool, at t: Date, hold: Double) -> Change? {
        let wants = isRaised ? clear : over
        guard wants else { since = nil; return nil }
        if since == nil { since = t }
        guard t.timeIntervalSince(since!) >= hold else { return nil }
        since = nil
        isRaised.toggle()
        return isRaised ? .raised : .cleared
    }
}

public struct ProbeStats: Sendable, Equatable {
    public var sent = 0, lost = 0
    public var last: Double?, average: Double?, minimum: Double?, maximum: Double?, p95: Double?
    /// Mean absolute difference between consecutive replies.
    public var jitter: Double?
    public var lossPercent: Double? { sent > 0 ? 100 * Double(lost) / Double(sent) : nil }
    public var availability: Double? { lossPercent.map { 100 - $0 } }

    public init(_ samples: ArraySlice<Sample>) {
        var replies: [Double] = [], deltas = 0.0, pairs = 0, previous: Double?
        for s in samples {
            sent += 1
            guard !s.isLost else { lost += 1; previous = nil; continue }
            if let previous { deltas += abs(s.v - previous); pairs += 1 }
            previous = s.v
            replies.append(s.v)
        }
        last = samples.last.flatMap { $0.isLost ? nil : $0.v }
        guard !replies.isEmpty else { return }
        average = replies.reduce(0, +) / Double(replies.count)
        jitter = pairs > 0 ? deltas / Double(pairs) : nil
        replies.sort()
        minimum = replies.first; maximum = replies.last
        p95 = replies[min(replies.count - 1, Int(Double(replies.count) * 0.95))]
    }
}

// MARK: - Correlation

/// A rule-based interpretation. Always shown apart from observations, with the evidence it rests on.
public struct Inference: Sendable, Equatable, Identifiable {
    public var statement: String
    public var basis: String
    public var id: String { statement }
}

public struct Incident: Sendable, Equatable, Identifiable {
    public var events: [NetEvent]
    public var inferences: [Inference]
    public var id: Int64 { events.first?.id ?? 0 }
    public var start: Date { events.first?.date ?? .distantPast }
    public var end: Date { events.last?.date ?? .distantPast }
    public var worst: EventState {
        events.contains { $0.state == .failure } ? .failure : events.contains { $0.state == .warning } ? .warning : .info
    }
    public var title: String {
        let failed = Set(events.filter { $0.state == .failure }.map(\.category))
        if failed.count > 1 { return "\(failed.count) systems affected" }
        return (events.first { $0.state == .failure } ?? events.first { $0.state == .warning } ?? events.first)?.title ?? ""
    }
}

public enum Correlator {
    public static let joinWindow = 20.0

    /// Groups events whose gaps are at most `joinWindow`, keeping groups that contain a warning or failure.
    public static func incidents(_ events: [NetEvent]) -> [Incident] {
        var groups: [[NetEvent]] = []
        for e in events.sorted(by: { ($0.date, $0.id) < ($1.date, $1.id) }) {
            if let l = groups.last?.last, e.date.timeIntervalSince(l.date) <= joinWindow { groups[groups.count - 1].append(e) }
            else { groups.append([e]) }
        }
        return groups.filter { $0.contains { $0.state == .failure || $0.state == .warning } }
            .map { Incident(events: $0, inferences: infer($0)) }.reversed()
    }

    public static func infer(_ ev: [NetEvent]) -> [Inference] {
        var out: [Inference] = []
        func first(_ k: EventKind..., category: EventCategory? = nil) -> NetEvent? {
            ev.first { k.contains($0.kind) && (category == nil || $0.category == category) }
        }
        func gap(_ a: NetEvent, _ b: NetEvent) -> String { String(format: "%.0f s", abs(b.date.timeIntervalSince(a.date))) }

        let gatewayDown = first(.probeDown, category: .gateway), internetDown = first(.probeDown, category: .internet)
        let vpnDown = first(.vpnDropped), dnsDown = first(.dnsFailed)
        guard let loss = [gatewayDown, internetDown, vpnDown, dnsDown].compactMap({ $0 }).min(by: { $0.date < $1.date }) else { return [] }

        if let s = first(.sleep, .wake) {
            out.append(.init(statement: "Failures may be a side effect of the Mac sleeping or waking",
                             basis: "\(s.title) was recorded \(gap(s, loss)) from the first failure."))
            return out
        }
        if let w = first(.wifiDisassociated, .wifiRoam, .wifiChannel), w.date <= loss.date.addingTimeInterval(2) {
            out.append(.init(statement: "Consistent with a Wi-Fi transition interrupting traffic",
                             basis: "\(w.title) was recorded \(gap(w, loss)) from the first failure. Order alone does not prove cause."))
        } else if let s = first(.wifiSignalLow), s.date <= loss.date {
            out.append(.init(statement: "Weak Wi-Fi signal may have contributed", basis: "\(s.detail). It preceded the first failure by \(gap(s, loss))."))
        }
        if gatewayDown == nil, internetDown != nil {
            out.append(.init(statement: "Loss appears to be beyond the local gateway",
                             basis: "Internet probes failed while no gateway outage was recorded."))
        }
        if vpnDown != nil, internetDown == nil, gatewayDown == nil {
            out.append(.init(statement: "Problem appears isolated to the VPN tunnel or its gateway",
                             basis: "The tunnel dropped while no gateway or internet outage was recorded."))
        }
        if dnsDown != nil, internetDown == nil, gatewayDown == nil, vpnDown == nil {
            out.append(.init(statement: "Problem appears isolated to the resolver",
                             basis: "Lookups failed while no connectivity outage was recorded."))
        }
        if let r = first(.cpuHigh, .memoryPressure, .thermal), r.date <= loss.date {
            out.append(.init(statement: "The Mac was under load, which can delay probes",
                             basis: "\(r.title) was recorded \(gap(r, loss)) before the first failure."))
        }
        return out
    }
}

// MARK: - Redaction

public enum Redactor {
    /// Masks names and addresses that identify a user, network or site.
    public static func redact(_ s: String, secrets: [String]) -> String {
        var out = s
        for x in secrets.filter({ $0.count > 2 }).sorted(by: { $0.count > $1.count }) {
            out = out.replacingOccurrences(of: x, with: "[redacted]", options: .caseInsensitive)
        }
        // Simple boundaries: the Unicode default joins "10.0.0.1,10.0.0.2" into one word and would skip addresses in CSV.
        let mac = /\b([0-9a-fA-F]{2}):[0-9a-fA-F]{2}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}:([0-9a-fA-F]{2})\b/.wordBoundaryKind(.simple)
        out = out.replacing(mac) { "\($0.output.1):··:··:··:··:\($0.output.2)" }
        let v4 = /\b(\d{1,3})\.(\d{1,3})\.\d{1,3}\.\d{1,3}\b/.wordBoundaryKind(.simple)
        out = out.replacing(v4) { "\($0.output.1).\($0.output.2).x.x" }
        // Needs "::" or at least five groups, so clock times such as 10:42:08 are left alone.
        let v6 = /\b([0-9a-fA-F]{1,4}):(?:(?:[0-9a-fA-F]{1,4}:){0,6}:[0-9a-fA-F:]*|(?:[0-9a-fA-F]{1,4}:){3,6}[0-9a-fA-F]{1,4})/.wordBoundaryKind(.simple)
        out = out.replacing(v6) { "\($0.output.1):…" }
        return out
    }
}
