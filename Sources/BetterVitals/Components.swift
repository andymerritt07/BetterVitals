import SwiftUI
import VitalsCore

/// Screen frame shared by every page: title row, optional controls, scrolling content.
struct Page<Trailing: View, Content: View>: View {
    var title: String, subtitle: String
    var scrolls = true
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(Theme.title)
                    Text(subtitle).font(Theme.body).foregroundStyle(Theme.text2).lineLimit(1).textSelection(.enabled)
                }
                Spacer(minLength: 16)
                trailing
            }
            .padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 12)
            Divider().overlay(Theme.line)
            if scrolls {
                ScrollView { VStack(alignment: .leading, spacing: 0) { content }.padding(.horizontal, 20).padding(.bottom, 20) }
            } else {
                VStack(alignment: .leading, spacing: 0) { content }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .foregroundStyle(Theme.text)
        .background(Theme.bg)
    }
}

/// Hairline-separated block with a heading.
struct Block<Trailing: View, Content: View>: View {
    var title: String, note: String?
    var first = false
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content

    init(_ title: String, note: String? = nil, first: Bool = false, @ViewBuilder trailing: () -> Trailing = { EmptyView() }, @ViewBuilder content: () -> Content) {
        self.title = title; self.note = note; self.first = first; self.trailing = trailing(); self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !first { Divider().overlay(Theme.line) }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title).font(Theme.section)
                if let note { Text(note).font(Theme.small).foregroundStyle(Theme.text3).lineLimit(1) }
                Spacer(minLength: 8)
                trailing
            }
            content
        }
        .padding(.top, first ? 12 : 14)
    }
}

struct Dot: View {
    var color: Color
    var body: some View { Circle().fill(color).frame(width: 7, height: 7) }
}

struct StateLabel: View {
    var state: LaneState, text: String
    var body: some View {
        HStack(spacing: 6) { Dot(color: state.color); Text(text).font(Theme.body) }
            .accessibilityElement(children: .combine)
    }
}

/// Shows a reading, or says why there is none.
struct ReadingText: View {
    var reading: Reading<String>
    var staleAfter = 15.0
    @Environment(Monitor.self) private var monitor

    var body: some View {
        switch reading {
        case .pending: Text("Waiting for data").foregroundStyle(Theme.text3)
        case .value(let v, let d):
            let age = monitor.clock - d.timeIntervalSince1970
            if monitor.isPaused { Text(v).foregroundStyle(Theme.text2).help("Monitoring is paused. Measured at \(Fmt.stamp(d)).") }
            else if age > staleAfter { Text("\(v)  stale \(Fmt.duration(age))").foregroundStyle(Theme.text3) }
            else { Text(v).textSelection(.enabled) }
        case .unavailable(let r): tag("Unavailable", r, "minus.circle")
        case .restricted(let r): tag("Restricted", r, "lock")
        case .unsupported(let r): tag("Not exposed", r, "nosign")
        }
    }

    private func tag(_ t: String, _ why: String, _ symbol: String) -> some View {
        Label(t, systemImage: symbol).labelStyle(.titleAndIcon).foregroundStyle(Theme.text3).help(why)
            .accessibilityLabel("\(t): \(why)")
    }
}

struct KV: View {
    var label: String, reading: Reading<String>
    var staleAfter = 15.0
    init(_ l: String, _ r: Reading<String>, staleAfter: Double = 15) { label = l; reading = r; self.staleAfter = staleAfter }
    init(_ l: String, _ v: String?) {
        label = l
        reading = v.flatMap { $0.isEmpty ? nil : $0 }.map { .value($0, at: .distantFuture) } ?? .unavailable("Not reported")
    }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).foregroundStyle(Theme.text2).frame(width: 112, alignment: .leading)
            ReadingText(reading: reading, staleAfter: staleAfter).lineLimit(2).truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .font(Theme.num).padding(.vertical, 2)
    }
}

/// Row of headline figures separated by hairlines.
struct StatStrip: View {
    struct Item: Identifiable { var id: String { label }; var label: String; var value: String; var unit = ""; var note = ""; var color = Theme.text }
    var items: [Item]
    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { n, i in
                if n > 0 { Rectangle().fill(Theme.line).frame(width: 1, height: 44).padding(.trailing, 16) }
                VStack(alignment: .leading, spacing: 1) {
                    Text(i.label).font(Theme.small).foregroundStyle(Theme.text2)
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(i.value).font(.system(size: 22, weight: .medium)).monospacedDigit().foregroundStyle(i.color)
                        Text(i.unit).font(Theme.body).foregroundStyle(Theme.text2)
                    }
                    Text(i.note.isEmpty ? " " : i.note).font(Theme.small).foregroundStyle(Theme.text3).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.vertical, 12)
    }
}

extension StatStrip.Item {
    /// Splits "42.6 Mbps" into figure and unit.
    init(_ label: String, _ text: String?, note: String = "", color: Color = Theme.text) {
        let p = (text ?? "—").split(separator: " ", maxSplits: 1).map(String.init)
        self.init(label: label, value: p[0], unit: p.count > 1 ? p[1] : "", note: note, color: text == nil ? Theme.text3 : color)
    }
}

struct RangePicker: View {
    @Bindable var scope: ChartScope
    var body: some View {
        HStack(spacing: 8) {
            Button { scope.offset += scope.window / 2 } label: { Image(systemName: "chevron.left") }.help("Earlier")
            Picker("Time range", selection: $scope.window) {
                ForEach(ChartScope.windows, id: \.1) { Text($0.0).tag($0.1) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            Button { scope.offset = max(0, scope.offset - scope.window / 2) } label: { Image(systemName: "chevron.right") }
                .disabled(scope.offset == 0).help("Later")
            if scope.offset > 0 { Button("Live") { scope.offset = 0 } }
        }
        .controlSize(.small)
        .onChange(of: scope.window) { scope.cursor = nil }
    }
}

struct Note: View {
    var text: String, symbol = "info.circle"
    var body: some View {
        Label(text, systemImage: symbol).font(Theme.small).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
    }
}

extension View {
    /// Table styling used on every screen.
    func dataTable() -> some View {
        self.font(Theme.num).tableStyle(.inset(alternatesRowBackgrounds: false)).scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 22)
            .background(PlainTableHeader())
    }
    /// Right-hand inspector column.
    func inspectorColumn() -> some View {
        self.frame(width: 288).frame(maxHeight: .infinity, alignment: .top).background(Theme.panel)
            .overlay(alignment: .leading) { Rectangle().fill(Theme.line).frame(width: 1) }
    }
}

/// SwiftUI draws table headers on a material that picks up the desktop picture. This gives them the app's own surface.
struct PlainTableHeader: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); fix() }
        override func layout() { super.layout(); fix() }
        private func fix() { DispatchQueue.main.async { [weak self] in self?.window?.contentView.map(Self.apply) } }
        private static func apply(_ v: NSView) {
            if let s = v as? NSScrollView, let t = s.documentView as? NSTableView, let h = t.headerView {
                func hide(_ x: NSView) { for c in x.subviews { if c is NSVisualEffectView { c.isHidden = true } else if c !== t { hide(c) } } }
                hide(s)
                h.superview?.wantsLayer = true
                h.superview?.layer?.backgroundColor = NSColor(Theme.panel).cgColor
                return
            }
            v.subviews.forEach(apply)
        }
    }
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ v: Probe, context: Context) {}
}
