import SwiftUI
import VitalsCore

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255)
    }
}

/// One palette for the whole app. Green, amber and red are only ever used for operational state.
enum Theme {
    static let bg = Color(hex: 0x0D1015), sidebar = Color(hex: 0x11151C), panel = Color(hex: 0x12161D), raised = Color(hex: 0x1B212B)
    static let line = Color(hex: 0x262D38), grid = Color(hex: 0x1E242E)
    static let text = Color(hex: 0xE7EAEF), text2 = Color(hex: 0xA3ACB9), text3 = Color(hex: 0x7E8897)
    static let blue = Color(hex: 0x3D8BF7), cyan = Color(hex: 0x38C6E6), slate = Color(hex: 0x93A3C1), violet = Color(hex: 0x8E86F0)
    static let ok = Color(hex: 0x4CC46B), warn = Color(hex: 0xE4B040), bad = Color(hex: 0xE65A50)
    static let series = [slate, cyan, blue, violet, Color(hex: 0x5F9EA8), Color(hex: 0xC3CBDA)]

    static let title = Font.system(size: 20, weight: .semibold), section = Font.system(size: 13, weight: .semibold)
    static let body = Font.system(size: 12), small = Font.system(size: 11)
    static let num = Font.system(size: 12).monospacedDigit(), smallNum = Font.system(size: 11).monospacedDigit()
    static let mono = Font.system(size: 11.5, design: .monospaced)
    static let gutter = 66.0
}

extension LaneState {
    var color: Color {
        switch self { case .ok: Theme.ok; case .degraded: Theme.warn; case .failed: Theme.bad; case .inactive: Theme.text3; case .noData: Theme.line }
    }
}

extension EventState {
    var color: Color { switch self { case .ok: Theme.ok; case .info: Theme.text3; case .warning: Theme.warn; case .failure: Theme.bad } }
    var symbol: String {
        switch self { case .ok: "checkmark.circle"; case .info: "info.circle"; case .warning: "exclamationmark.triangle"; case .failure: "xmark.octagon" }
    }
    var title: String { switch self { case .ok: "OK"; case .info: "Info"; case .warning: "Warning"; case .failure: "Failure" } }
}

extension EventCategory {
    var symbol: String {
        switch self {
        case .wifi: "wifi"; case .gateway: "wifi.router"; case .internet: "globe"; case .vpn: "checkmark.shield"; case .dns: "text.magnifyingglass"
        case .target: "scope"; case .interface: "cable.connector"; case .routing: "arrow.triangle.branch"; case .cpu: "cpu"
        case .memory: "memorychip"; case .disk: "internaldrive"; case .system: "laptopcomputer"
        }
    }
}

extension Lane {
    var symbol: String {
        switch self { case .wifi: "wifi"; case .gateway: "wifi.router"; case .internet: "globe"; case .vpn: "checkmark.shield"
        case .dns: "text.magnifyingglass"; case .cpu: "cpu"; case .memory: "memorychip"; case .disk: "internaldrive" }
    }
}

enum Fmt {
    static func ms(_ v: Double) -> String { v < 10 ? String(format: "%.1f ms", v) : String(format: "%.0f ms", v) }
    static func latency(_ v: Double) -> String { v < 1 ? String(format: "%.2f ms", v) : ms(v) }
    static func bps(_ v: Double) -> String {
        v >= 1e9 ? String(format: "%.2f Gbps", v / 1e9) : v >= 1e6 ? String(format: "%.1f Mbps", v / 1e6)
            : v >= 1e3 ? String(format: "%.0f kbps", v / 1e3) : String(format: "%.0f bps", v)
    }
    static func bytes(_ v: UInt64) -> String { scale(Double(v), 1024, ["B", "KB", "MB", "GB", "TB"]) }
    static func disk(_ v: Int64) -> String { scale(Double(v), 1000, ["B", "KB", "MB", "GB", "TB"]) }
    static func rate(_ v: Double) -> String { scale(v, 1000, ["B/s", "KB/s", "MB/s", "GB/s"]) }
    static func scale(_ v: Double, _ base: Double, _ units: [String]) -> String {
        var v = v, i = 0
        while v >= base, i < units.count - 1 { v /= base; i += 1 }
        return String(format: i == 0 || v >= 100 ? "%.0f %@" : "%.1f %@", v, units[i])
    }
    static func pct(_ v: Double) -> String { String(format: v < 10 && v > 0 ? "%.1f%%" : "%.0f%%", v) }
    static func count(_ v: UInt64) -> String { v.formatted() }
    static func duration(_ s: Double) -> String {
        let s = Int(s.rounded())
        if s < 60 { return "\(s) s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        if s < 86400 { return "\(s / 3600)h \(s % 3600 / 60)m" }
        return "\(s / 86400)d \(s % 86400 / 3600)h"
    }
    static let clock: DateFormatter = make("HH:mm:ss"), dayClock: DateFormatter = make("MMM d HH:mm:ss")
    static let hm: DateFormatter = make("HH:mm"), day: DateFormatter = make("MMM d")
    private static func make(_ f: String) -> DateFormatter { let d = DateFormatter(); d.dateFormat = f; return d }
    static func stamp(_ d: Date) -> String { (Calendar.current.isDateInToday(d) ? clock : dayClock).string(from: d) }
}

extension String { var orDash: String { isEmpty ? "—" : self } }
extension Optional where Wrapped == String { var orDash: String { self?.orDash ?? "—" } }
