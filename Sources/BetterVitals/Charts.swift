import SwiftUI
import VitalsCore

struct ChartSeries: Identifiable {
    var key: String, name: String, color: Color
    var fill = false
    /// Longest gap still drawn as a continuous line.
    var maxGap = 12.0
    var id: String { key }
}

/// Hand-drawn time series. Every chart uses the same left gutter, window and cursor, so stacked charts line up exactly.
struct TimeChart: View {
    var series: [ChartSeries]
    var scope: ChartScope
    var domain: ClosedRange<Double>? = nil
    var minimumTop = 1.0
    var unit = 1.0
    var height = 110.0
    var format: (Double) -> String
    var reference: (Double, String)? = nil
    var showsTime = true
    var gutter = Theme.gutter
    @Environment(Monitor.self) private var monitor
    @Environment(HistoryCache.self) private var history

    var body: some View {
        let end = monitor.clock - scope.offset, start = end - scope.window
        let data = series.map { s in scope.needsHistory ? history.samples(s.key)[...] : monitor.buffer(s.key).window(start - 10, end) }
        let empty = data.allSatisfy { $0.allSatisfy(\.isLost) }
        let (dom, rows) = domain.map { ($0, height < 70 ? 2 : 4) } ?? auto(data)
        VStack(alignment: .leading, spacing: 4) {
            legend(data)
            Canvas { ctx, size in draw(ctx, size, data, dom, rows, start, end) }
                .frame(height: height + (showsTime ? 16 : 0))
                .overlay { CursorLayer(scope: scope, start: start, end: end, height: height, gutter: gutter) }
                .overlay {
                    if empty { Text(scope.needsHistory ? "No samples stored for this range" : "No samples in this range").font(Theme.small).foregroundStyle(Theme.text3) }
                }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(zip(series, data).map { s, d in "\(s.name): \(d.last.map { $0.isLost ? "no reply" : format($0.v) } ?? "no data")" }.joined(separator: ", "))
    }

    /// Round axis: a 1, 2 or 5 step that covers the data. `unit` makes byte axes land on whole GB.
    private func auto(_ data: [ArraySlice<Sample>]) -> (ClosedRange<Double>, Int) {
        let top = data.joined().reduce(minimumTop) { $1.hi.isNaN ? $0 : max($0, $1.hi) } / unit
        let raw = top / Double(height < 70 ? 2 : 4), p = pow(10, log10(raw).rounded(.down))
        let step = ([1, 2, 5].first { $0 * p >= raw * 0.999 } ?? 10) * p
        let n = max(1, Int((top / step).rounded(.up)))
        return (0...(Double(n) * step * unit), n)
    }

    private static func tick(_ s: String) -> String { s.replacing(/(\d)\.0+(?=\D|$)/) { "\($0.output.1)" } }

    private func legend(_ data: [ArraySlice<Sample>]) -> some View {
        HStack(spacing: 14) {
            if let c = scope.cursor { Text(Fmt.stamp(Date(timeIntervalSince1970: c))).font(Theme.smallNum).foregroundStyle(Theme.text2) }
            Spacer(minLength: 0)
            ForEach(Array(series.enumerated()), id: \.element.id) { i, s in
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 1).fill(s.color).frame(width: 10, height: 2.5)
                    Text(s.name).foregroundStyle(Theme.text2)
                    Text(readout(data[i], s)).foregroundStyle(Theme.text)
                }
                .font(Theme.smallNum).lineLimit(1)
            }
        }
        .padding(.leading, gutter).frame(height: 14)
    }

    private func readout(_ d: ArraySlice<Sample>, _ s: ChartSeries) -> String {
        guard let c = scope.cursor else { return d.last.map { $0.isLost ? "no reply" : format($0.v) } ?? "—" }
        guard let n = d.min(by: { abs($0.t - c) < abs($1.t - c) }), abs(n.t - c) < max(s.maxGap, scope.window / 200) else { return "—" }
        return n.isLost ? "no reply" : format(n.v)
    }

    private func draw(_ ctx: GraphicsContext, _ size: CGSize, _ data: [ArraySlice<Sample>], _ dom: ClosedRange<Double>, _ rows: Int, _ start: Double, _ end: Double) {
        let g = gutter, w = size.width - g, h = height, span = dom.upperBound - dom.lowerBound
        guard w > 10, span > 0 else { return }
        func x(_ t: Double) -> Double { g + (t - start) / (end - start) * w }
        func y(_ v: Double) -> Double { h - (min(max(v, dom.lowerBound), dom.upperBound) - dom.lowerBound) / span * (h - 4) }

        for i in 0...rows {
            let v = dom.lowerBound + span * Double(i) / Double(rows), yy = y(v)
            ctx.stroke(Path { $0.move(to: .init(x: g, y: yy)); $0.addLine(to: .init(x: size.width, y: yy)) }, with: .color(i == 0 ? Theme.line : Theme.grid), lineWidth: 1)
            ctx.draw(Text(Self.tick(format(v))).font(.system(size: 10)).monospacedDigit().foregroundStyle(Theme.text3), at: .init(x: g - 8, y: min(max(6, yy), h - (showsTime ? 0 : 5))), anchor: .trailing)
        }
        TimeAxis.draw(ctx, start: start, end: end, gutter: g, width: w, height: h, labels: showsTime)

        var clip = ctx
        clip.clip(to: Path(CGRect(x: g, y: 0, width: w, height: h + 1)))
        for (s, d) in zip(series, data) {
            let gap = scope.needsHistory ? max(s.maxGap, scope.window / 700 * 3, 120) : s.maxGap
            var line = Path(), area = Path(), band = Path(), last: Sample?, x0 = 0.0
            func close(_ l: Sample) { area.addLine(to: .init(x: x(l.t), y: h)); area.addLine(to: .init(x: x0, y: h)); area.closeSubpath() }
            for p in d {
                if p.isLost {
                    if let l = last { close(l); last = nil }
                    clip.fill(Path(CGRect(x: x(p.t) - 0.75, y: h - 6, width: 1.5, height: 6)), with: .color(Theme.bad))
                    continue
                }
                let pt = CGPoint(x: x(p.t), y: y(p.v))
                if let l = last, p.t - l.t <= gap { line.addLine(to: pt); area.addLine(to: pt) } else {
                    if let l = last { close(l) }
                    line.move(to: pt); area.move(to: .init(x: pt.x, y: h)); area.addLine(to: pt); x0 = pt.x
                }
                if p.hi > p.lo { band.move(to: .init(x: pt.x, y: y(p.lo))); band.addLine(to: .init(x: pt.x, y: y(p.hi))) }
                last = p
            }
            if let l = last { close(l) }
            if s.fill { clip.fill(area, with: .color(s.color.opacity(0.16))) }
            clip.stroke(band, with: .color(s.color.opacity(0.28)), lineWidth: 1)
            clip.stroke(line, with: .color(s.color), style: .init(lineWidth: 1.4, lineJoin: .round))
        }
        if let (v, label) = reference, dom.contains(v) {
            ctx.stroke(Path { $0.move(to: .init(x: g, y: y(v))); $0.addLine(to: .init(x: size.width, y: y(v))) }, with: .color(Theme.text2), style: .init(lineWidth: 1, dash: [4, 4]))
            ctx.draw(Text(label).font(.system(size: 10)).foregroundStyle(Theme.text2), at: .init(x: size.width - 4, y: y(v) - 8), anchor: .trailing)
        }
    }
}

enum TimeAxis {
    static let steps: [Double] = [10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 14400, 21600, 43200, 86400]
    static func draw(_ ctx: GraphicsContext, start: Double, end: Double, gutter g: Double, width w: Double, height h: Double, labels: Bool) {
        let want = max(2, w / 95)
        let step = steps.first { (end - start) / $0 <= want } ?? 86400
        let tz = Double(TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: end)))
        var t = ((start + tz) / step).rounded(.up) * step - tz
        let f = step >= 86400 ? Fmt.day : step < 60 ? Fmt.clock : Fmt.hm
        while t <= end {
            let x = g + (t - start) / (end - start) * w
            ctx.stroke(Path { $0.move(to: .init(x: x, y: 0)); $0.addLine(to: .init(x: x, y: h)) }, with: .color(Theme.grid), lineWidth: 1)
            if labels, x > g + 14, x < g + w - 14 {
                ctx.draw(Text(f.string(from: Date(timeIntervalSince1970: t))).font(.system(size: 10)).monospacedDigit().foregroundStyle(Theme.text3), at: .init(x: x, y: h + 10))
            }
            t += step
        }
    }
}

/// Drawn apart from the data so that moving the mouse never redraws the series.
struct CursorLayer: View {
    var scope: ChartScope, start: Double, end: Double, height: Double, gutter: Double
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width - gutter
            Color.clear.contentShape(Rectangle())
                .onContinuousHover { p in
                    if case .active(let pt) = p, pt.x >= gutter, w > 0 { scope.cursor = start + (pt.x - gutter) / w * (end - start) }
                    else { scope.cursor = nil }
                }
            if let c = scope.cursor, c >= start, c <= end {
                Rectangle().fill(Theme.text2.opacity(0.7)).frame(width: 1, height: height)
                    .offset(x: gutter + (c - start) / (end - start) * w).allowsHitTesting(false)
            }
        }
    }
}

/// State bars for each subsystem, aligned with the charts under them.
struct LaneTimeline: View {
    var lanes: [Lane], transitions: [LaneTransition], events: [NetEvent], scope: ChartScope
    var selection: ClosedRange<Double>?
    var onPick: (Double) -> Void = { _ in }
    @Environment(Monitor.self) private var monitor
    private let row = 20.0
    static let gutter = 118.0

    var body: some View {
        let end = monitor.clock - scope.offset, start = end - scope.window, h = Double(lanes.count) * row + 12
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(lanes) { l in
                    HStack(spacing: 6) { Image(systemName: l.symbol).frame(width: 16).foregroundStyle(Theme.text2); Text(l.title) }
                        .font(Theme.small).frame(height: row)
                }
                Text("Events").font(Theme.small).foregroundStyle(Theme.text3).frame(height: 12)
            }
            .frame(width: Self.gutter, alignment: .leading)
            Canvas { ctx, size in
                func x(_ t: Double) -> Double { (min(max(t, start), end) - start) / (end - start) * size.width }
                TimeAxis.draw(ctx, start: start, end: end, gutter: 0, width: size.width, height: h, labels: true)
                for (i, l) in lanes.enumerated() {
                    let tr = transitions.filter { $0.lane == l }, y = Double(i) * row + 4
                    ctx.fill(Path(CGRect(x: 0, y: y, width: size.width, height: row - 8)), with: .color(Theme.raised))
                    for (n, t) in tr.enumerated() where t.state != .noData {
                        let a = x(t.t), b = x(n + 1 < tr.count ? tr[n + 1].t : end)
                        guard b > a || t.state == .failed else { continue }
                        ctx.fill(Path(CGRect(x: a, y: y, width: max(b - a, t.state == .failed ? 2 : 0.5), height: row - 8)),
                                 with: .color(t.state.color.opacity(t.state == .ok ? 0.62 : t.state == .inactive ? 0.35 : 1)))
                    }
                }
                for e in events where e.date.timeIntervalSince1970 >= start {
                    ctx.fill(Path(CGRect(x: x(e.date.timeIntervalSince1970) - 0.75, y: h - 9, width: 1.5, height: 8)), with: .color(e.state.color))
                }
                if let s = selection {
                    let r = CGRect(x: x(s.lowerBound) - 3, y: 0, width: x(s.upperBound) - x(s.lowerBound) + 6, height: h)
                    ctx.fill(Path(r), with: .color(Theme.blue.opacity(0.14)))
                    ctx.stroke(Path(r), with: .color(Theme.blue), lineWidth: 1)
                }
            }
            .frame(height: h + 16)
            .overlay {
                GeometryReader { geo in
                    Color.clear.contentShape(Rectangle())
                        .onContinuousHover { p in
                            if case .active(let pt) = p { scope.cursor = start + pt.x / geo.size.width * (end - start) } else { scope.cursor = nil }
                        }
                        .onTapGesture { pt in onPick(start + pt.x / geo.size.width * (end - start)) }
                    if let c = scope.cursor, c >= start, c <= end {
                        Rectangle().fill(Theme.text2.opacity(0.7)).frame(width: 1, height: h)
                            .offset(x: (c - start) / (end - start) * geo.size.width).allowsHitTesting(false)
                    }
                }
            }
        }
    }
}

struct HistoryLoader: ViewModifier {
    var keys: [String], scope: ChartScope
    @Environment(Monitor.self) private var monitor
    @Environment(HistoryCache.self) private var history
    func body(content: Content) -> some View {
        content.task(id: "\(keys)\(scope.window)\(scope.offset)") {
            guard scope.needsHistory else { return }
            while !Task.isCancelled {
                let end = monitor.clock - scope.offset
                await history.load(keys, from: end - scope.window, to: end, store: monitor.store)
                try? await Task.sleep(for: .seconds(max(20, scope.window / 700)))
            }
        }
    }
}

extension View {
    func loadsHistory(_ keys: [String], _ scope: ChartScope) -> some View { modifier(HistoryLoader(keys: keys, scope: scope)) }
}
