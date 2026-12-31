import SwiftUI
import VitalsCore

struct EventsScreen: View {
    var scope: ChartScope
    @Environment(Monitor.self) private var monitor
    @State private var events: [NetEvent] = []
    @State private var transitions: [LaneTransition] = []
    @State private var incidents: [Incident] = []
    @State private var search = ""
    @State private var category: EventCategory?
    @State private var problemsOnly = false
    @State private var selection: Int64?

    private var filtered: [NetEvent] {
        events.filter {
            (category == nil || $0.category == category) && (!problemsOnly || $0.state == .warning || $0.state == .failure)
                && (search.isEmpty || "\($0.title) \($0.detail) \($0.interface) \($0.source)".localizedCaseInsensitiveContains(search))
        }
    }

    var body: some View {
        let m = monitor
        let picked = events.first { $0.id == selection }
        let incident = picked.flatMap { p in incidents.first { $0.events.contains { $0.id == p.id } } }
        let targets = m.targetSeries()
        Page(title: "Events", subtitle: "Observed changes on one timeline", scrolls: false) {
            HStack(spacing: 10) { Button("Export CSV…") { Report.exportEvents(filtered) }.controlSize(.small); RangePicker(scope: scope) }
        } content: {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    LaneTimeline(lanes: Lane.allCases, transitions: transitions, events: filtered, scope: scope,
                                 selection: incident.map { $0.start.timeIntervalSince1970...$0.end.timeIntervalSince1970 } ?? picked.map { $0.date.timeIntervalSince1970...$0.date.timeIntervalSince1970 }) { t in
                        selection = filtered.min { abs($0.date.timeIntervalSince1970 - t) < abs($1.date.timeIntervalSince1970 - t) }?.id
                    }.padding(.top, 12)
                    HStack(spacing: 16) {
                        ForEach([LaneState.ok, .degraded, .failed, .inactive, .noData], id: \.self) { s in HStack(spacing: 5) { Rectangle().fill(s.color).frame(width: 9, height: 9); Text(s.title) } }
                    }.font(Theme.small).foregroundStyle(Theme.text2).padding(.vertical, 6).padding(.leading, LaneTimeline.gutter)
                    TimeChart(series: [.init(key: "wifi.rssi", name: "RSSI", color: Theme.slate)], scope: scope, domain: -100 ... -20, height: 40, format: { "\(Int($0.rounded())) dBm" }, showsTime: false, gutter: LaneTimeline.gutter)
                    TimeChart(series: targets, scope: scope, minimumTop: 40, height: 52, format: Fmt.ms, showsTime: false, gutter: LaneTimeline.gutter)
                    TimeChart(series: [.init(key: "cpu.total", name: "CPU", color: Theme.blue)], scope: scope, domain: 0...100, height: 40, format: Fmt.pct, showsTime: false, gutter: LaneTimeline.gutter)
                    HStack(spacing: 10) {
                        TextField("Search events", text: $search).textFieldStyle(.roundedBorder).frame(width: 220)
                        Picker("Category", selection: $category) { Text("All categories").tag(EventCategory?.none); ForEach(EventCategory.allCases) { Text($0.title).tag(EventCategory?.some($0)) } }.labelsHidden().fixedSize()
                        Toggle("Problems only", isOn: $problemsOnly).toggleStyle(.checkbox)
                        Spacer()
                        Text("\(filtered.count) events, \(incidents.count) incidents").font(Theme.small).foregroundStyle(Theme.text2)
                    }.controlSize(.small).padding(.vertical, 10)
                    Table(filtered, selection: $selection) {
                        TableColumn("Time") { Text(Fmt.stamp($0.date)) }.width(108)
                        TableColumn("Category") { e in Label(e.category.title, systemImage: e.category.symbol).foregroundStyle(Theme.text2) }.width(116)
                        TableColumn("Interface") { Text($0.interface.orDash).foregroundStyle(Theme.text2) }.width(60)
                        TableColumn("Observed state") { e in HStack(spacing: 6) { Dot(color: e.state.color); Text(e.title) } }.width(min: 170)
                        TableColumn("Details") { e in Text(e.detail).foregroundStyle(Theme.text2).help(e.detail) }.width(min: 220)
                    }.dataTable()
                }.padding(.horizontal, 20)
                inspector(picked, incident)
            }
        }
        .task(id: "\(scope.window)|\(scope.offset)|\(m.eventRevision)|\(Int(m.clock / 10))|\(m.lanes.hashValue)") { await load() }
        .loadsHistory(["wifi.rssi", "cpu.total"] + targets.map(\.key), scope)
    }

    private func load() async {
        let end = monitor.clock - scope.offset, start = end - scope.window
        async let e = monitor.store.events(from: start, to: end + 5)
        async let s = monitor.store.states(from: start, to: end)
        let (ev, st) = await (e, s)
        if Task.isCancelled { return }
        if ev != events { events = ev; incidents = Correlator.incidents(ev) }
        transitions = st
    }

    private func inspector(_ e: NetEvent?, _ i: Incident?) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let e {
                    Text(i?.title ?? e.title).font(.system(size: 14, weight: .semibold)).padding(.top, 12)
                    Text(i.flatMap { $0.end > $0.start ? $0 : nil }.map { "\(Fmt.stamp($0.start)) to \(Fmt.clock.string(from: $0.end)) (\(Fmt.duration($0.end.timeIntervalSince($0.start))))" } ?? Fmt.stamp(e.date)).font(Theme.num).foregroundStyle(Theme.text2).padding(.top, 2)
                    rule
                    Text("Selected event").font(Theme.section).padding(.bottom, 4)
                    KV("Event", e.title); KV("Detail", e.detail); KV("Source", e.source)
                    if !e.interface.isEmpty { KV("Interface", e.interface) }
                    if let i {
                        rule
                        Text("Observed sequence").font(Theme.section).padding(.bottom, 6)
                        ForEach(i.events) { s in
                            HStack(alignment: .top, spacing: 8) {
                                Dot(color: s.state.color).padding(.top, 4)
                                Text(Fmt.clock.string(from: s.date)).foregroundStyle(Theme.text2)
                                VStack(alignment: .leading, spacing: 1) { Text(s.title).fontWeight(s.id == e.id ? .semibold : .regular); Text(s.detail).foregroundStyle(Theme.text2).lineLimit(3) }
                            }.font(Theme.smallNum).padding(.vertical, 4)
                        }
                        rule
                        Text("Inferred, not measured").font(Theme.section).padding(.bottom, 4)
                        if i.inferences.isEmpty { Text("No rule matches this sequence, so no cause is suggested.").font(Theme.body).foregroundStyle(Theme.text2) }
                        ForEach(i.inferences) { n in
                            VStack(alignment: .leading, spacing: 3) { Text(n.statement).font(Theme.body).italic(); Text(n.basis).font(Theme.small).foregroundStyle(Theme.text2) }.padding(.vertical, 5)
                        }
                        Note(text: "Events within \(Int(Correlator.joinWindow)) seconds of each other are grouped. Order alone does not prove cause.").padding(.top, 8)
                    }
                } else {
                    Text("Incidents in range").font(Theme.section).padding(.vertical, 12)
                    if incidents.isEmpty { Text("No warnings or failures recorded.").font(Theme.body).foregroundStyle(Theme.text3) }
                    ForEach(incidents.prefix(40)) { i in
                        Button { selection = i.events.first { $0.state == .failure || $0.state == .warning }?.id } label: {
                            HStack(alignment: .top, spacing: 8) {
                                Dot(color: i.worst.color).padding(.top, 4)
                                VStack(alignment: .leading, spacing: 1) { Text(i.title); Text("\(Fmt.stamp(i.start)) · \(i.events.count) events").foregroundStyle(Theme.text2) }
                                Spacer(minLength: 0)
                            }.font(Theme.num).padding(.vertical, 5).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Divider().overlay(Theme.grid)
                    }
                    Note(text: "Select an event to see what was observed around it.").padding(.top, 12)
                }
            }.textSelection(.enabled).padding(.horizontal, 16).padding(.bottom, 16)
        }.foregroundStyle(Theme.text).inspectorColumn()
    }

    private var rule: some View { Divider().overlay(Theme.line).padding(.vertical, 10) }
}
