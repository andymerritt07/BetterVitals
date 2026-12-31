import SwiftUI
import VitalsCore

struct CPUScreen: View {
    var scope: ChartScope
    @Environment(Monitor.self) private var monitor
    var body: some View {
        let m = monitor, c = m.system?.cpu
        Page(title: "CPU", subtitle: "\(Machine.chip) · \(Machine.cores.count) cores", scrolls: false) { RangePicker(scope: scope) } content: {
            VStack(alignment: .leading, spacing: 0) {
                StatStrip(items: [
                    .init(label: "Total", value: c.map { Fmt.pct($0.total) } ?? "—", note: "of all cores"),
                    .init(label: "User / system", value: c.map { "\(Fmt.pct($0.user)) / \(Fmt.pct($0.system))" } ?? "—"),
                    .init(label: "Load average", value: c?.load.first.map { String(format: "%.2f", $0) } ?? "—", note: c.map { $0.load.dropFirst().map { String(format: "%.2f", $0) }.joined(separator: ", ") + " (5, 15 min)" } ?? ""),
                    .init(label: "GPU", value: m.system?.gpu.map(Fmt.pct) ?? "—", note: m.system?.gpu == nil ? "Not reported by driver" : "Device utilization"),
                    .init(label: "Thermal state", value: m.system?.thermal.title ?? "—", note: "Temperatures: no public API"),
                ])
                TimeChart(series: [.init(key: "cpu.total", name: "Total", color: Theme.blue, fill: true), .init(key: "cpu.system", name: "System", color: Theme.slate)], scope: scope, domain: 0...100, height: 130, format: Fmt.pct, showsTime: false)
                TimeChart(series: [.init(key: "gpu", name: "GPU", color: Theme.cyan)], scope: scope, domain: 0...100, height: 50, format: Fmt.pct).padding(.top, 6)
                Block("Cores", note: "Current interval") { CoreBars(usage: c?.cores ?? []) }
                ProcessBlock(title: "Top processes by CPU", order: KeyPathComparator(\.cpuSort, order: .reverse))
            }.padding(.horizontal, 20)
        }
        .loadsHistory(["cpu.total", "cpu.system", "gpu"], scope)
    }
}

struct CoreBars: View {
    var usage: [Double]
    var body: some View {
        HStack(spacing: 10) {
            ForEach(Machine.cores) { c in
                let v = c.id < usage.count ? usage[c.id] : 0
                VStack(spacing: 4) {
                    ZStack(alignment: .bottom) {
                        Rectangle().fill(Theme.raised)
                        Rectangle().fill(c.cluster == "Efficiency" ? Theme.slate : Theme.blue).frame(height: 44 * min(1, v / 100))
                    }.frame(height: 44)
                    Text(Fmt.pct(v)).foregroundStyle(Theme.text)
                    Text("\(c.id) \(c.cluster)").foregroundStyle(Theme.text3).lineLimit(1).minimumScaleFactor(0.8)
                }
                .font(Theme.smallNum).frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore).accessibilityLabel("Core \(c.id), \(c.cluster): \(Fmt.pct(v))")
            }
        }
    }
}

struct MemoryScreen: View {
    var scope: ChartScope
    @Environment(Monitor.self) private var monitor
    var body: some View {
        let m = monitor.system?.memory
        let gb: (Double) -> String = { Fmt.bytes(UInt64(max(0, $0))) }
        Page(title: "Memory", subtitle: "\(Fmt.bytes(ProcessInfo.processInfo.physicalMemory)) installed", scrolls: false) { RangePicker(scope: scope) } content: {
            VStack(alignment: .leading, spacing: 0) {
                StatStrip(items: [
                    .init("Used", m.map { Fmt.bytes($0.used) }, note: "App, wired and compressed"),
                    .init(label: "Pressure", value: m.map { $0.pressure == .normal ? "Normal" : $0.pressure == .warning ? "Warning" : "Critical" } ?? "—", note: "Kernel memory status",
                          color: m.map { $0.pressure == .normal ? Theme.text : $0.pressure == .warning ? Theme.warn : Theme.bad } ?? Theme.text3),
                    .init("Swap used", m.map { Fmt.bytes($0.swapUsed) }, note: m.map { "of \(Fmt.bytes($0.swapTotal)) allocated" } ?? ""),
                    .init("Swap in", m.map { Fmt.rate($0.swapInRate) }), .init("Swap out", m.map { Fmt.rate($0.swapOutRate) }),
                ])
                if let m { Composition(m: m) }
                TimeChart(series: [.init(key: "mem.used", name: "Used", color: Theme.violet, fill: true), .init(key: "mem.compressed", name: "Compressed", color: Theme.cyan), .init(key: "mem.swap", name: "Swap", color: Theme.slate)],
                          scope: scope, minimumTop: Double(ProcessInfo.processInfo.physicalMemory), unit: 1_073_741_824, height: 120, format: gb, showsTime: false).padding(.top, 12)
                TimeChart(series: [.init(key: "mem.swapin", name: "Swap in", color: Theme.cyan), .init(key: "mem.swapout", name: "Swap out", color: Theme.blue)], scope: scope, minimumTop: 1e6, height: 50, format: Fmt.rate).padding(.top, 6)
                ProcessBlock(title: "Top processes by memory", order: KeyPathComparator(\.memory, order: .reverse))
            }.padding(.horizontal, 20)
        }
        .loadsHistory(["mem.used", "mem.compressed", "mem.swap", "mem.swapin", "mem.swapout"], scope)
    }

    private struct Composition: View {
        var m: MemoryUsage
        var body: some View {
            let parts: [(String, UInt64, Color)] = [("App", m.app, Theme.violet), ("Wired", m.wired, Theme.blue), ("Compressed", m.compressed, Theme.cyan), ("Cached files", m.cached, Theme.slate.opacity(0.6)), ("Free", m.free, Theme.raised)]
            let total = Double(max(1, parts.reduce(0) { $0 + $1.1 }))
            VStack(alignment: .leading, spacing: 6) {
                GeometryReader { g in HStack(spacing: 1) { ForEach(parts, id: \.0) { p in Rectangle().fill(p.2).frame(width: max(0, (g.size.width - 4) * Double(p.1) / total)) } } }.frame(height: 12)
                HStack(spacing: 18) { ForEach(parts, id: \.0) { p in HStack(spacing: 5) { Rectangle().fill(p.2).frame(width: 8, height: 8); Text(p.0).foregroundStyle(Theme.text2); Text(Fmt.bytes(p.1)) } } }.font(Theme.smallNum)
            }
        }
    }
}

struct DiskScreen: View {
    var scope: ChartScope
    @Environment(Monitor.self) private var monitor
    var body: some View {
        let m = monitor, d = m.physicalDisk, id = d?.id ?? "disk0"
        Page(title: "Disk", subtitle: d.map { "\($0.model) (\($0.id))" } ?? "Waiting for data", scrolls: false) { RangePicker(scope: scope) } content: {
            VStack(alignment: .leading, spacing: 0) {
                StatStrip(items: [
                    .init("Read", d.map { Fmt.rate($0.readRate) }, note: d.map { "\(Int($0.readOps)) operations/s" } ?? ""),
                    .init("Write", d.map { Fmt.rate($0.writeRate) }, note: d.map { "\(Int($0.writeOps)) operations/s" } ?? ""),
                    .init("Read latency", d?.readLatency.map(Fmt.latency), note: d?.readLatency == nil ? "No reads this interval" : "Mean per operation"),
                    .init("Write latency", d?.writeLatency.map(Fmt.latency), note: d?.writeLatency == nil ? "No writes this interval" : "Mean per operation"),
                    .init(label: "I/O errors", value: d.map { "\($0.errors)" } ?? "—", note: "Since boot", color: (d?.errors ?? 0) > 0 ? Theme.bad : Theme.text),
                ])
                TimeChart(series: [.init(key: "disk.\(id).read", name: "Read", color: Theme.cyan, fill: true), .init(key: "disk.\(id).write", name: "Write", color: Theme.blue)], scope: scope, minimumTop: 1e6, height: 110, format: Fmt.rate, showsTime: false)
                TimeChart(series: [.init(key: "disk.\(id).rlat", name: "Read latency", color: Theme.cyan, maxGap: 30), .init(key: "disk.\(id).wlat", name: "Write latency", color: Theme.blue, maxGap: 30)], scope: scope, minimumTop: 1, height: 56, format: Fmt.latency).padding(.top, 6)
                Block("Volumes", note: "Available includes space macOS can purge on demand") {
                    VStack(spacing: 0) {
                        ForEach(m.volumes) { v in
                            HStack(spacing: 14) {
                                Text(v.name).frame(width: 190, alignment: .leading)
                                GeometryReader { g in ZStack(alignment: .leading) { Rectangle().fill(Theme.raised); Rectangle().fill(Theme.blue.opacity(0.8)).frame(width: g.size.width * Double(v.total - v.available) / Double(v.total)) } }.frame(height: 9)
                                Text("\(Fmt.disk(v.available)) available").frame(width: 130, alignment: .trailing)
                                Text("\(Fmt.disk(v.freeNow)) free now").foregroundStyle(Theme.text2).frame(width: 130, alignment: .trailing)
                                Text("of \(Fmt.disk(v.total))").foregroundStyle(Theme.text2).frame(width: 80, alignment: .trailing)
                                Text(v.format + (v.isReadOnly ? ", read-only" : "")).foregroundStyle(Theme.text2).frame(width: 170, alignment: .leading)
                            }.font(Theme.num).lineLimit(1).frame(height: 24)
                            Divider().overlay(Theme.grid)
                        }
                    }
                }
                ProcessBlock(title: "Top processes by disk I/O", order: KeyPathComparator(\.diskTotal, order: .reverse))
            }.padding(.horizontal, 20)
        }
        .loadsHistory(["read", "write", "rlat", "wlat"].map { "disk.\(id).\($0)" }, scope)
    }
}

struct ProcessBlock: View {
    var title: String
    var order: KeyPathComparator<ProcessRow>
    @Environment(Monitor.self) private var monitor
    var body: some View {
        Block(title, note: monitor.processDate.map { "Updated \(Fmt.stamp($0))" } ?? "Collecting first samples…") { ProcessTable(filter: "", mineOnly: false, sort: [order]) }
            .frame(maxHeight: .infinity).task { await monitor.watchProcesses(network: false) }
    }
}

struct ProcessTable: View {
    var filter: String, mineOnly: Bool
    var network = false
    @State var sort: [KeyPathComparator<ProcessRow>]
    @State private var selection: Int32?
    @Environment(Monitor.self) private var monitor

    var body: some View {
        let rows = monitor.processes.filter { (!mineOnly || $0.uid == getuid()) && (filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) || "\($0.pid)" == filter) }.sorted(using: sort)
        Table(rows, selection: $selection, sortOrder: $sort) {
            TableColumn("Process", value: \.name) { Text($0.name).help($0.path) }.width(min: 180)
            TableColumn("PID", value: \.pid) { Text(verbatim: "\($0.pid)") }.width(56)
            TableColumn("CPU", value: \.cpuSort) { Text($0.cpu.map { String(format: "%.1f%%", $0) } ?? "—") }.width(62)
            TableColumn("Memory", value: \.memory) { p in
                Text(Fmt.bytes(p.memory)).foregroundStyle(p.footprint == nil ? Theme.text2 : Theme.text)
                    .help(p.footprint == nil ? "Resident size. macOS hides the full footprint of other users' processes." : "Physical footprint, as in Activity Monitor")
            }.width(76)
            TableColumn("Disk read", value: \.readSort) { io($0.diskRead, $0) }.width(80)
            TableColumn("Disk write", value: \.writeSort) { io($0.diskWrite, $0) }.width(80)
            if network { TableColumn("Network", value: \.netTotal) { Text($0.netIn == nil ? "—" : Fmt.bps($0.netTotal * 8)) }.width(86) }
            TableColumn("User", value: \.uid) { Text(userName($0.uid)).foregroundStyle(Theme.text2) }.width(90)
        }.dataTable()
    }

    private func io(_ v: Double?, _ p: ProcessRow) -> some View {
        Text(p.diskReadable ? v.map(Fmt.rate) ?? "—" : "Restricted").foregroundStyle(p.diskReadable ? Theme.text : Theme.text3)
            .help(p.diskReadable ? "" : "macOS only reveals disk I/O for your own processes")
    }

    private static var names: [UInt32: String] = [:]
    private func userName(_ u: UInt32) -> String {
        if let n = Self.names[u] { return n }
        let n = getpwuid(u).map { String(cString: $0.pointee.pw_name) } ?? "\(u)"
        Self.names[u] = n
        return n
    }
}

struct ProcessesScreen: View {
    @Environment(Monitor.self) private var monitor
    @State private var filter = ""
    @State private var mine = false
    var body: some View {
        Page(title: "Processes", subtitle: "\(monitor.processes.count) running" + (monitor.processDate.map { " · updated \(Fmt.stamp($0))" } ?? ""), scrolls: false) {
            HStack(spacing: 12) {
                Toggle("My processes", isOn: $mine).toggleStyle(.checkbox)
                TextField("Name or PID", text: $filter).textFieldStyle(.roundedBorder).frame(width: 200)
            }.controlSize(.small)
        } content: {
            ProcessTable(filter: filter, mineOnly: mine, network: true, sort: [KeyPathComparator(\.cpuSort, order: .reverse)])
            Note(text: "CPU is percent of one core. Memory in grey is resident size, shown where macOS hides the full footprint.").padding(.horizontal, 20).padding(.vertical, 10)
        }
        .task { await monitor.watchProcesses(network: true) }
    }
}
