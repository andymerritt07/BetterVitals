import Foundation
import Observation
import VitalsCore

/// The last hour of one metric, kept in memory for live charts.
@Observable final class SeriesBuffer {
    private(set) var samples: [Sample] = []
    static let span = 3600.0

    func append(_ s: Sample) {
        samples.append(s)
        // Trim in blocks so appends stay cheap.
        if let first = samples.first, s.t - first.t > Self.span + 300 {
            samples.removeFirst(samples.firstIndex { $0.t >= s.t - Self.span } ?? 0)
        }
    }

    func preload(_ old: [Sample]) { samples = old + samples.filter { $0.t > (old.last?.t ?? 0) } }

    func window(_ from: Double, _ to: Double) -> ArraySlice<Sample> {
        let a = lowerBound(from), b = lowerBound(to.nextUp)
        return samples[a..<max(a, b)]
    }

    private func lowerBound(_ t: Double) -> Int {
        var lo = 0, hi = samples.count
        while lo < hi { let m = (lo + hi) / 2; if samples[m].t < t { lo = m + 1 } else { hi = m } }
        return lo
    }
}

/// The time window and cursor shared by every chart on a screen, which is what keeps them synchronized.
@Observable final class ChartScope {
    var window = 300.0
    /// Seconds back from now. Zero follows live data.
    var offset = 0.0
    var cursor: Double?
    static let windows: [(String, Double)] = [("1m", 60), ("5m", 300), ("15m", 900), ("1h", 3600), ("6h", 21600), ("24h", 86400), ("7d", 604800)]
    var needsHistory: Bool { window + offset > SeriesBuffer.span }
}

/// Loads long windows from disk, bucketed to roughly one point per pixel.
@Observable final class HistoryCache {
    private(set) var data: [String: [Sample]] = [:]
    private var wanted: Set<String> = []

    func samples(_ key: String) -> [Sample] { data[key] ?? [] }

    func load(_ keys: [String], from: Double, to: Double, store: Store) async {
        for k in keys {
            let s = await store.history(k, from: from, to: to, maxPoints: 700)
            if Task.isCancelled { return }
            data[k] = s
        }
    }

    func clear() { data = [:] }
}
