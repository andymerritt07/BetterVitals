import Foundation
import IOKit
import IOKit.ps

public struct CPUUsage: Sendable, Equatable {
    public var user = 0.0, system = 0.0
    public var total: Double { user + system }
    public var cores: [Double] = []
    public var load: [Double] = []
}

public struct CoreInfo: Sendable, Equatable, Identifiable {
    public var id: Int
    public var cluster: String
}

public struct MemoryUsage: Sendable, Equatable {
    public enum Pressure: Int, Sendable { case normal = 1, warning = 2, critical = 4 }
    public var total: UInt64 = 0, app: UInt64 = 0, wired: UInt64 = 0, compressed: UInt64 = 0, cached: UInt64 = 0, free: UInt64 = 0
    public var swapUsed: UInt64 = 0, swapTotal: UInt64 = 0
    public var swapInRate = 0.0, swapOutRate = 0.0
    public var pressure = Pressure.normal
    /// Same definition as Activity Monitor: app + wired + compressed.
    public var used: UInt64 { app + wired + compressed }
}

public struct DiskIO: Sendable, Equatable, Identifiable {
    public var id: String
    public var model: String
    public var isVirtual: Bool
    public var readRate = 0.0, writeRate = 0.0, readOps = 0.0, writeOps = 0.0
    /// Mean completion time per operation over the interval, nil when no I/O happened.
    public var readLatency: Double?, writeLatency: Double?
    public var errors: UInt64 = 0
    public var totalRead: UInt64 = 0, totalWritten: UInt64 = 0
}

public struct Volume: Sendable, Equatable, Identifiable {
    public var id: String { path }
    public var path: String, name: String, format: String
    public var total: Int64, available: Int64, freeNow: Int64
    public var isInternal: Bool, isReadOnly: Bool
}

public struct PowerInfo: Sendable, Equatable {
    public init() {}
    public var onBattery = false
    public var percent: Int?
    public var charging = false
}

public struct SystemSnapshot: Sendable, Equatable {
    public var date = Date.now
    public var cpu: CPUUsage?
    public var memory: MemoryUsage?
    public var disks: [DiskIO] = []
    public var gpu: Double?
    public var thermal = ProcessInfo.ThermalState.nominal
}

/// Turns kernel counters into rates. The first sample has no CPU or disk rates because there is nothing to compare with.
public actor SystemSampler {
    private struct DiskCounters { var rb, wb, ro, wo, rt, wt: UInt64 }
    private var lastTicks: [[UInt32]] = []
    private var lastDisks: [String: DiskCounters] = [:]
    private var lastSwap: (UInt64, UInt64)?
    private var lastTime: UInt64 = 0

    public init() {}

    public func reset() { lastTicks = []; lastDisks = [:]; lastSwap = nil; lastTime = 0 }

    public func sample() -> SystemSnapshot {
        let now = DispatchTime.now().uptimeNanoseconds
        let dt = lastTime == 0 ? 0 : Double(now - lastTime) / 1e9
        lastTime = now
        return SystemSnapshot(cpu: cpu(), memory: memory(dt), disks: disks(dt), gpu: Self.gpu(),
                              thermal: ProcessInfo.processInfo.thermalState)
    }

    private func cpu() -> CPUUsage? {
        var count: natural_t = 0, info: processor_info_array_t?, n: mach_msg_type_number_t = 0
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        guard host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &count, &info, &n) == KERN_SUCCESS, let info else { return nil }
        defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(Int(n) * MemoryLayout<integer_t>.stride)) }
        let ticks = (0..<Int(count)).map { c in (0..<4).map { UInt32(bitPattern: info[c * 4 + $0]) } }
        defer { lastTicks = ticks }
        guard lastTicks.count == ticks.count else { return nil }
        var u = CPUUsage(), sums = [0.0, 0.0, 0.0, 0.0]
        for (a, b) in zip(lastTicks, ticks) {
            let d = zip(a, b).map { Double($1 &- $0) }   // user, system, idle, nice
            let total = d.reduce(0, +)
            u.cores.append(total > 0 ? 100 * (total - d[2]) / total : 0)
            for i in 0..<4 { sums[i] += d[i] }
        }
        let all = sums.reduce(0, +)
        guard all > 0 else { return nil }
        u.user = 100 * (sums[0] + sums[3]) / all
        u.system = 100 * sums[1] / all
        var l = [0.0, 0.0, 0.0]
        getloadavg(&l, 3)
        u.load = l
        return u
    }

    private func memory(_ dt: Double) -> MemoryUsage? {
        var vm = vm_statistics64()
        var n = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let ok = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { host_statistics64(host, HOST_VM_INFO64, $0, &n) }
        }
        guard ok == KERN_SUCCESS else { return nil }
        let page = UInt64(getpagesize())
        var m = MemoryUsage()
        m.total = ProcessInfo.processInfo.physicalMemory
        m.app = UInt64(vm.internal_page_count &- min(vm.internal_page_count, vm.purgeable_count)) * page
        m.wired = UInt64(vm.wire_count) * page
        m.compressed = UInt64(vm.compressor_page_count) * page
        m.cached = UInt64(vm.external_page_count + vm.purgeable_count) * page
        m.free = UInt64(vm.free_count &- min(vm.free_count, vm.speculative_count)) * page
        var sw = xsw_usage(), len = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &sw, &len, nil, 0) == 0 { m.swapUsed = sw.xsu_used; m.swapTotal = sw.xsu_total }
        var level: Int32 = 1
        len = 4
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &len, nil, 0) == 0 {
            m.pressure = .init(rawValue: Int(level)) ?? .normal
        }
        if let l = lastSwap, dt > 0 {
            m.swapInRate = Double(vm.swapins &- l.0) * Double(page) / dt
            m.swapOutRate = Double(vm.swapouts &- l.1) * Double(page) / dt
        }
        lastSwap = (vm.swapins, vm.swapouts)
        return m
    }

    private func disks(_ dt: Double) -> [DiskIO] {
        var out: [DiskIO] = []
        Self.forEach("IOBlockStorageDriver") { s in
            guard let st = Self.property(s, "Statistics") as? [String: NSNumber],
                  let bsd = IORegistryEntrySearchCFProperty(s, kIOServicePlane, "BSD Name" as CFString, kCFAllocatorDefault,
                                                            IOOptionBits(kIORegistryIterateRecursively)) as? String else { return }
            func up(_ k: String) -> [String: Any]? {
                IORegistryEntrySearchCFProperty(s, kIOServicePlane, k as CFString, kCFAllocatorDefault,
                    IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) as? [String: Any]
            }
            let proto = up("Protocol Characteristics"), dev = up("Device Characteristics")
            var d = DiskIO(id: bsd, model: (dev?["Product Name"] as? String)?.trimmingCharacters(in: .whitespaces) ?? "Disk",
                           isVirtual: proto?["Physical Interconnect"] as? String == "Virtual Interface")
            func v(_ k: String) -> UInt64 { st[k]?.uint64Value ?? 0 }
            let c = DiskCounters(rb: v("Bytes (Read)"), wb: v("Bytes (Write)"), ro: v("Operations (Read)"),
                                 wo: v("Operations (Write)"), rt: v("Total Time (Read)"), wt: v("Total Time (Write)"))
            d.errors = v("Errors (Read)") + v("Errors (Write)")
            d.totalRead = c.rb; d.totalWritten = c.wb
            if let l = lastDisks[bsd], dt > 0, c.rb >= l.rb, c.wb >= l.wb, c.ro >= l.ro, c.wo >= l.wo, c.rt >= l.rt, c.wt >= l.wt {
                d.readRate = Double(c.rb - l.rb) / dt; d.writeRate = Double(c.wb - l.wb) / dt
                d.readOps = Double(c.ro - l.ro) / dt; d.writeOps = Double(c.wo - l.wo) / dt
                if c.ro > l.ro { d.readLatency = Double(c.rt - l.rt) / Double(c.ro - l.ro) / 1e6 }
                if c.wo > l.wo { d.writeLatency = Double(c.wt - l.wt) / Double(c.wo - l.wo) / 1e6 }
            }
            lastDisks[bsd] = c
            out.append(d)
        }
        return out.sorted { ($0.isVirtual ? 1 : 0, $0.id) < ($1.isVirtual ? 1 : 0, $1.id) }
    }

    static func gpu() -> Double? {
        var v: Double?
        forEach("IOAccelerator") { s in
            if let p = property(s, "PerformanceStatistics") as? [String: Any], let n = p["Device Utilization %"] as? NSNumber {
                v = max(v ?? 0, n.doubleValue)
            }
        }
        return v
    }

    static func forEach(_ cls: String, _ body: (io_registry_entry_t) -> Void) {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &it) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(it) }
        while case let s = IOIteratorNext(it), s != 0 { body(s); IOObjectRelease(s) }
    }

    static func property(_ e: io_registry_entry_t, _ k: String) -> Any? {
        IORegistryEntryCreateCFProperty(e, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}

public enum Machine {
    static func sysctlString(_ n: String) -> String? {
        var len = 0
        guard sysctlbyname(n, nil, &len, nil, 0) == 0, len > 0 else { return nil }
        var b = [CChar](repeating: 0, count: len)
        return sysctlbyname(n, &b, &len, nil, 0) == 0 ? cString(b) : nil
    }

    public static let chip = sysctlString("machdep.cpu.brand_string") ?? "Unknown CPU"

    /// Core-to-cluster mapping from the device tree; cluster names from the kernel, as they differ between chips.
    public static let cores: [CoreInfo] = (0..<ProcessInfo.processInfo.processorCount).map { i in
        let e = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus/cpu\(i)")
        defer { if e != 0 { IOObjectRelease(e) } }
        guard e != 0, let d = SystemSampler.property(e, "cluster-type") as? Data, let c = d.first else {
            return CoreInfo(id: i, cluster: "Core")
        }
        let level = c == UInt8(ascii: "E") ? "hw.perflevel1.name" : "hw.perflevel0.name"
        return CoreInfo(id: i, cluster: sysctlString(level) ?? String(UnicodeScalar(c)))
    }

    public static var bootTime: Date? {
        var tv = timeval(), len = MemoryLayout<timeval>.size
        return sysctlbyname("kern.boottime", &tv, &len, nil, 0) == 0 ? Date(timeIntervalSince1970: Double(tv.tv_sec)) : nil
    }

    public static func power() -> PowerInfo {
        var p = PowerInfo()
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else { return p }
        p.onBattery = (IOPSGetProvidingPowerSourceType(blob)?.takeUnretainedValue() as String?) == kIOPSBatteryPowerValue
        for s in list {
            guard let d = IOPSGetPowerSourceDescription(blob, s)?.takeUnretainedValue() as? [String: Any],
                  d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
            p.percent = d[kIOPSCurrentCapacityKey] as? Int
            p.charging = d[kIOPSIsChargingKey] as? Bool ?? false
        }
        return p
    }

    public static func volumes() -> [Volume] {
        let keys: Set<URLResourceKey> = [.volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
                                         .volumeAvailableCapacityForImportantUsageKey, .volumeIsInternalKey,
                                         .volumeIsReadOnlyKey, .volumeLocalizedFormatDescriptionKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys), options: .skipHiddenVolumes) ?? []
        return urls.compactMap { u in
            guard let r = try? u.resourceValues(forKeys: keys), let total = r.volumeTotalCapacity, total > 0 else { return nil }
            let free = Int64(r.volumeAvailableCapacity ?? 0)
            let important = r.volumeAvailableCapacityForImportantUsage ?? 0
            return Volume(path: u.path, name: r.volumeName ?? u.path, format: r.volumeLocalizedFormatDescription ?? "—",
                          total: Int64(total), available: important > 0 ? important : free, freeNow: free,
                          isInternal: r.volumeIsInternal ?? false, isReadOnly: r.volumeIsReadOnly ?? false)
        }
    }
}

// MARK: - Processes

public struct ProcessRow: Sendable, Identifiable, Equatable {
    public var pid: Int32, parent: Int32, uid: UInt32
    public var path: String
    public var name: String
    /// Percent of one core over the last interval. nil on the first sample of a process.
    public var cpu: Double?
    public var residentBytes: UInt64
    /// Activity Monitor's "Memory" figure; macOS only reveals it for the user's own processes.
    public var footprint: UInt64?
    public var diskRead: Double?, diskWrite: Double?
    public var diskReadable: Bool
    public var netIn: Double?, netOut: Double?
    public var id: Int32 { pid }
    public var memory: UInt64 { footprint ?? residentBytes }
    public var netTotal: Double { (netIn ?? 0) + (netOut ?? 0) }
    public var diskTotal: Double { (diskRead ?? 0) + (diskWrite ?? 0) }
    public var cpuSort: Double { cpu ?? -1 }
}

/// Per-process usage. Only runs while a screen that needs it is visible.
public actor ProcessSampler {
    private struct Last { var cpu: Double, read: UInt64, written: UInt64 }
    private var last: [Int32: Last] = [:]
    private var lastNet: [Int32: (UInt64, UInt64)] = [:]
    private var lastTime: UInt64 = 0

    public init() {}

    public func sample(network: Bool) async -> [ProcessRow] {
        async let ps = Shell.run("/bin/ps", ["-Axo", "pid=,ppid=,uid=,time=,rss=,comm="], timeout: 5)
        async let nt = network ? Shell.run("/usr/bin/nettop", ["-P", "-L", "1", "-x", "-n", "-J", "bytes_in,bytes_out"], timeout: 8) : nil
        let (psOut, netOut) = await (ps.output, nt?.output)
        let now = DispatchTime.now().uptimeNanoseconds
        let dt = lastTime == 0 ? 0 : Double(now - lastTime) / 1e9
        lastTime = now
        let net = netOut.map(Self.parseNettop)
        var next: [Int32: Last] = [:]
        var rows = Self.parsePS(psOut)
        for i in rows.indices {
            let pid = rows[i].row.pid
            var usage = rusage_info_v4()
            let ok = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) } == 0
            }
            let l = last[pid]
            if let l, dt > 0, rows[i].cpuTime >= l.cpu { rows[i].row.cpu = 100 * (rows[i].cpuTime - l.cpu) / dt }
            if ok {
                rows[i].row.footprint = usage.ri_phys_footprint
                rows[i].row.diskReadable = true
                if let l, dt > 0, usage.ri_diskio_bytesread >= l.read, usage.ri_diskio_byteswritten >= l.written {
                    rows[i].row.diskRead = Double(usage.ri_diskio_bytesread - l.read) / dt
                    rows[i].row.diskWrite = Double(usage.ri_diskio_byteswritten - l.written) / dt
                }
            }
            next[pid] = Last(cpu: rows[i].cpuTime, read: usage.ri_diskio_bytesread, written: usage.ri_diskio_byteswritten)
            if let n = net?[pid], let p = lastNet[pid], dt > 0, n.0 >= p.0, n.1 >= p.1 {
                rows[i].row.netIn = Double(n.0 - p.0) / dt
                rows[i].row.netOut = Double(n.1 - p.1) / dt
            }
        }
        last = next
        lastNet = net ?? [:]
        return rows.map(\.row)
    }

    static func parsePS(_ text: String) -> [(row: ProcessRow, cpuTime: Double)] {
        text.split(separator: "\n").compactMap { line in
            let f = line.split(separator: " ", maxSplits: 5, omittingEmptySubsequences: true)
            guard f.count == 6, let pid = Int32(f[0]), let ppid = Int32(f[1]), let uid = UInt32(f[2]), let rss = UInt64(f[4]) else { return nil }
            let path = f[5].trimmingCharacters(in: .whitespaces)
            return (ProcessRow(pid: pid, parent: ppid, uid: uid, path: path, name: (path as NSString).lastPathComponent,
                               residentBytes: rss * 1024, diskReadable: false), seconds(f[3]))
        }
    }

    /// ps TIME: `[[dd-]hh:]mm:ss.cc`
    static func seconds(_ s: Substring) -> Double {
        let d = s.split(separator: "-")
        let days = d.count == 2 ? Double(d[0]) ?? 0 : 0
        return days * 86400 + (d.last ?? "").split(separator: ":").reduce(0) { $0 * 60 + (Double($1) ?? 0) }
    }

    static func parseNettop(_ text: String) -> [Int32: (UInt64, UInt64)] {
        var out: [Int32: (UInt64, UInt64)] = [:]
        for line in text.split(separator: "\n") {
            let f = line.split(separator: ",", omittingEmptySubsequences: false)
            guard f.count >= 3, let dot = f[0].lastIndex(of: "."), let pid = Int32(f[0][f[0].index(after: dot)...]),
                  let i = UInt64(f[1]), let o = UInt64(f[2]) else { continue }
            out[pid] = (i, o)
        }
        return out
    }
}
