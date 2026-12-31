import Foundation

/// What an access point says about itself in its beacon.
public struct BeaconInfo: Sendable, Equatable {
    /// Share of time the access point senses its channel busy, 0 to 100. Only some access points report it.
    public var utilization: Double?
    public var clients: Int?
    public var streams: Int?
    public var neighborReports = false, bssTransition = false, fastTransition = false
    /// Direction of the second channel at 40 MHz: 1 above, -1 below.
    public var secondary = 0
    public init() {}

    public init(elements d: [UInt8]) {
        var i = 0, ht: Int?, vht: Int?, he: Int?
        func maps(_ b: ArraySlice<UInt8>) -> Int? {   // two bits per stream, 3 means unsupported
            guard b.count >= 2 else { return nil }
            let v = Int(b[b.startIndex]) | Int(b[b.startIndex + 1]) << 8
            return (0..<8).last { (v >> ($0 * 2)) & 3 != 3 }.map { $0 + 1 }
        }
        while i + 2 <= d.count {
            let id = d[i], n = Int(d[i + 1]), a = i + 2
            guard a + n <= d.count else { break }
            let b = Array(d[a..<a + n])
            switch id {
            case 11 where n >= 5: clients = Int(b[0]) | Int(b[1]) << 8; utilization = Double(b[2]) / 255 * 100
            case 45 where n >= 7: ht = b[3..<7].filter { $0 != 0 }.count
            case 54: fastTransition = true
            case 61 where n >= 2: secondary = b[1] & 3 == 1 ? 1 : b[1] & 3 == 3 ? -1 : 0
            case 70 where n >= 1: neighborReports = b[0] & 2 != 0
            case 127 where n >= 3: bssTransition = b[2] & 8 != 0
            case 191 where n >= 6: vht = maps(b[4..<6])
            case 255 where n >= 20 && b[0] == 35: he = maps(b[18..<20])
            default: break
            }
            i = a + n
        }
        streams = he ?? vht ?? ht
    }
}

/// Channel arithmetic, in channel numbers. One number is 5 MHz.
public enum ChannelPlan {
    static let five = [Array(stride(from: 36, through: 64, by: 4)), Array(stride(from: 100, through: 144, by: 4)), Array(stride(from: 149, through: 177, by: 4))]

    public static func megahertz(_ width: String) -> Int { Int(width.prefix { $0.isNumber }) ?? 20 }
    public static func isDFS(_ ch: Int, band: String) -> Bool { band == "5 GHz" && (52...144).contains(ch) }

    /// The 20 MHz channels a radio occupies.
    public static func members(_ ch: Int, band: String, width: Int, secondary: Int = 0) -> [Int] {
        let n = max(1, width / 20)
        if band == "2.4 GHz" { return n == 1 || secondary == 0 ? [ch] : [ch, ch + 4 * secondary].sorted() }
        let run = band == "6 GHz" ? Array(stride(from: 1, through: 233, by: 4)) : five.first { $0.contains(ch) } ?? [ch]
        guard let k = run.firstIndex(of: ch) else { return [ch] }
        let s = k / n * n
        return Array(run[s..<min(run.count, s + n)])
    }

    public static func span(_ ch: Int, band: String, width: Int, secondary: Int = 0) -> ClosedRange<Double> {
        let m = members(ch, band: band, width: width, secondary: secondary)
        return Double(m.first!) - 2 ... Double(m.last!) + 2
    }

    /// Non-overlapping choices for one band and width.
    public static func choices(band: String, width: Int) -> [[Int]] {
        if band == "2.4 GHz" { return [[1], [6], [11]] }
        let runs = band == "6 GHz" ? [Array(stride(from: 1, through: 233, by: 4))] : five.map { $0.filter { $0 <= 165 } }
        let n = max(1, width / 20)
        return runs.flatMap { r in stride(from: 0, to: r.count, by: n).map { Array(r[$0..<min(r.count, $0 + n)]) }.filter { $0.count == n } }
    }
}

public extension ScannedNetwork {
    var span: ClosedRange<Double> { ChannelPlan.span(channel, band: band, width: ChannelPlan.megahertz(width), secondary: beacon.secondary) }
    /// Access points usually give each network name a BSSID that differs only in its first and last bytes, so this groups them. An estimate.
    var radio: String {
        guard let p = bssid?.split(separator: ":"), p.count == 6 else { return "\(id)" }
        return "\(band)/\(channel)/" + p[1...4].joined(separator: ":")
    }
}

public struct ChannelLoad: Sendable, Identifiable, Equatable {
    public var id: Int { members[0] }
    public var members: [Int], band: String
    /// Estimated number of separate access points overlapping this block, without the one in use.
    public var radios: Int
    public var strongest: Int?
    /// Highest airtime use reported by any access point here, including the one in use.
    public var utilization: Double?
    public var isCurrent: Bool, isDFS: Bool
    var score: Double
    public var label: String { members.count == 1 ? "\(members[0])" : "\(members[0])–\(members.last!)" }
}

public enum ChannelAnalysis {
    /// Scans repeat some entries, and can list the connected access point at 20 MHz although the link is wider.
    public static func tidy(_ nets: [ScannedNetwork], link: WiFiSnapshot?) -> [ScannedNetwork] {
        var seen = Set<String>()
        return nets.filter { n in n.bssid.map { seen.insert("\($0)/\(n.ssid ?? "")/\(n.channel)").inserted } ?? true }.map { n in
            guard let link, link.associated, n.bssid != nil, n.bssid == link.bssid, n.channel == link.channel else { return n }
            var n = n; n.width = link.width; return n
        }
    }

    public static func loads(_ nets: [ScannedNetwork], band: String, width: Int, current: WiFiSnapshot?) -> [ChannelLoad] {
        let own = nets.first { $0.bssid != nil && $0.bssid == current?.bssid }?.radio
        let mine = current.flatMap { $0.associated && $0.band == band ? ChannelPlan.members($0.channel, band: band, width: width) : nil }
        return ChannelPlan.choices(band: band, width: width).map { m in
            let lo = Double(m[0]) - 2, hi = Double(m.last!) + 2
            let here = nets.filter { $0.band == band && $0.span.lowerBound < hi && $0.span.upperBound > lo }
            let others = Dictionary(grouping: here.filter { $0.radio != own }, by: \.radio).values.compactMap { $0.map(\.rssi).max() }
            return ChannelLoad(members: m, band: band, radios: others.count, strongest: others.max(), utilization: here.compactMap(\.beacon.utilization).max(),
                               isCurrent: mine.map { !Set($0).isDisjoint(with: m) } ?? false, isDFS: m.contains { ChannelPlan.isDFS($0, band: band) },
                               score: others.reduce(0) { $0 + Double(max(0, $1 + 95)) })
        }
    }

    /// A clearly quieter block, or nil when moving would not obviously help. Blocks shared with radar are left out.
    public static func quieter(_ l: [ChannelLoad]) -> ChannelLoad? {
        guard let c = l.first(where: \.isCurrent), c.radios > 0, let b = l.filter({ !$0.isDFS && !$0.isCurrent }).min(by: { $0.score < $1.score }), b.score < c.score * 0.6 else { return nil }
        // Reported airtime is a measurement; signal counts are only a proxy. Moving gains nothing when airtime here is already low or is higher there.
        if let now = c.utilization, now < 40 || (b.utilization ?? 0) >= now { return nil }
        return b
    }
}

public struct WiFiFinding: Sendable, Identifiable, Equatable {
    public var id: String { title }
    public var title: String, value: String, state: LaneState, detail: String
}

public enum WiFiDiagnosis {
    public struct Input: Sendable {
        public var link: WiFiSnapshot, networks: [ScannedNetwork], gateway: ProbeStats, rates: [Double], roams: Int, lowSignal: Double
        public init(link: WiFiSnapshot, networks: [ScannedNetwork], gateway: ProbeStats, rates: [Double], roams: Int, lowSignal: Double) {
            self.link = link; self.networks = networks; self.gateway = gateway; self.rates = rates; self.roams = roams; self.lowSignal = lowSignal
        }
    }

    public static func run(_ i: Input) -> [WiFiFinding] {
        let w = i.link
        guard w.associated else { return [.init(title: "Connection", value: "Not connected", state: .failed, detail: "Join a Wi-Fi network to run the checks.")] }
        var out: [WiFiFinding] = []
        func add(_ t: String, _ v: String, _ s: LaneState, _ d: String) { out.append(.init(title: t, value: v, state: s, detail: d)) }

        let r = Double(w.rssi)
        add("Signal", "\(w.rssi) dBm", r < i.lowSignal - 10 ? .failed : r < i.lowSignal ? .degraded : .ok,
            r >= -50 ? "Excellent. Distance and walls are not limiting this link." : r >= -67 ? "Good enough for calls and video." : r >= i.lowSignal ? "Usable, but calls may suffer. Moving closer to the access point would help." : "Weak. Expect slow speeds and dropouts. Move closer or add an access point.")
        if let s = w.snr {
            add("Signal to noise", "\(s) dB", s < 15 ? .failed : s < 25 ? .degraded : .ok,
                s >= 25 ? "Enough margin for the fastest rates." : "Low margin. The radio falls back to slower rates. Noise is \(w.noise) dBm.")
        }
        let g = i.gateway
        if g.sent >= 10, let p = g.p95 {
            let loss = g.lossPercent ?? 0, bad = p > 50 || loss >= 1, strong = (w.snr ?? 0) >= 25
            add("Delay to router", String(format: "p95 %.0f ms, loss %.1f%%", p, loss), loss >= 5 ? .failed : bad ? .degraded : .ok,
                !bad ? "Replies from the router are quick and steady." : strong
                    ? "Replies are often late although the signal is strong, so weak signal does not explain it. Possible causes are a busy channel, a loaded router, or Wi-Fi power saving. These readings cannot tell which."
                    : "Replies are late or missing, and the signal margin is low, which may be the cause.")
        }
        if i.rates.count >= 10 {
            let s = i.rates.sorted(), median = s[s.count / 2], peak = s.last!
            add("Transmit rate", "\(Int(median)) Mbps typical", median < peak * 0.5 ? .degraded : .ok,
                median < peak * 0.5 ? "Usually less than half of the \(Int(peak)) Mbps peak, so the radio is often falling back." : "Holds close to its \(Int(peak)) Mbps peak. Short dips during a scan are normal.")
        }

        let own = i.networks.first { $0.bssid != nil && $0.bssid == w.bssid }
        let load = ChannelAnalysis.loads(i.networks, band: w.band, width: ChannelPlan.megahertz(w.width), current: w)
        if i.networks.isEmpty { add("Channel", "Channel \(w.channel)", .noData, "Scan to see what else is on this channel.") }
        else if let c = load.first(where: \.isCurrent) {
            let near = (c.strongest ?? -100) >= -75, q = ChannelAnalysis.quieter(load)
            var d = c.radios == 0 ? "No other access point was heard on these channels." : "Shares airtime with about \(c.radios) other access point\(c.radios == 1 ? "" : "s"), the strongest at \(c.strongest!) dBm."
            if near, q == nil, let u = c.utilization, u < 40 { d += " Reported airtime use is only \(Int(u.rounded()))%, so sharing should cost little." }
            if let q, near { d += " Channel \(q.label) looks quieter from here: \(q.radios) heard\(q.strongest.map { ", strongest \($0) dBm" } ?? ""). The access point's owner can change this." }
            add("Channel", "\(c.label), \(w.width)", near && q != nil ? .degraded : .ok, d)
        }
        // The same access point may publish this under only some of its network names.
        let mine = own.map { o in i.networks.filter { $0.radio == o.radio } } ?? []
        let report = own?.beacon.utilization != nil ? own?.beacon : mine.first { $0.beacon.utilization != nil }?.beacon
        if let u = report?.utilization {
            add("Airtime in use", "\(Int(u.rounded()))%", u >= 75 ? .failed : u >= 50 ? .degraded : .ok,
                "Reported by your access point\(own?.beacon.clients.map { ", with \($0) connected client\($0 == 1 ? "" : "s")" } ?? ""). " + (u >= 50 ? "Devices are waiting for a turn to send." : "There is room to spare."))
        } else if own != nil { add("Airtime in use", "Not reported", .noData, "Your access point does not publish channel use, and macOS does not measure it.") }

        if let name = w.ssid, let me = w.bssid {
            let same = i.networks.filter { $0.ssid == name && $0.bssid != me }
            if let b = same.max(by: { $0.rssi < $1.rssi }), b.rssi >= w.rssi + 10, w.rssi < -60 {
                add("Access point choice", "\(b.rssi) dBm available", .degraded, "Another access point for \(name) on channel \(b.channel) is \(b.rssi - w.rssi) dB stronger. Turning Wi-Fi off and on would make the Mac choose again.")
            } else if w.band == "2.4 GHz", let b = same.first(where: { $0.band != "2.4 GHz" && $0.rssi >= -70 }) {
                add("Access point choice", "\(b.band) available", .degraded, "\(name) is also on \(b.band) at \(b.rssi) dBm, which is usually faster and less crowded.")
            } else { add("Access point choice", same.isEmpty ? "Only one heard" : "Best of \(same.count + 1)", .ok, same.isEmpty ? "No other access point with this name is in range." : "No clearly better access point with this name is in range.") }
        }
        if w.band == "2.4 GHz", !out.contains(where: { $0.title == "Access point choice" && $0.state == .degraded }) { add("Band", w.band, .degraded, "Slower and more crowded than 5 or 6 GHz. Use a faster band if the network offers one.") }
        if ChannelPlan.isDFS(w.channel, band: w.band) { add("Radar channel", "DFS", .ok, "The access point must leave this channel if it detects radar, which would briefly drop the connection.") }
        add("Roaming, 24 hours", "\(i.roams)", i.roams > 20 ? .degraded : .ok, i.roams > 20 ? "Frequent changes between access points can interrupt calls." : "Changes between access points are not frequent.")
        if let b = own?.beacon {
            let k = [(b.neighborReports, "802.11k"), (b.bssTransition, "802.11v"), (b.fastTransition, "802.11r")].filter(\.0).map(\.1)
            add("Roaming support", k.isEmpty ? "None advertised" : k.joined(separator: ", "), .ok, "Helps devices move between access points. It matters only with more than one.")
        }
        let open = w.security == "Open" || w.security.contains("WEP"), old = w.security.hasPrefix("WPA ") || w.security.hasPrefix("WPA/")
        add("Security", w.security, open ? .failed : old ? .degraded : .ok,
            open ? "Traffic can be read by anyone nearby unless a site or VPN encrypts it." : old ? "Outdated. Use WPA2 or WPA3 if the access point allows it." : w.security.contains("WPA3") ? "Current standard." : "Fine. WPA3 is stronger if the access point supports it.")
        return out
    }
}
