import Foundation
import IOKit.ps

public struct InfoRow: Sendable, Equatable, Identifiable {
    public var id = UUID()
    public var label: String, value: String
    /// Serial numbers and other identifiers: hidden until asked for, and never exported.
    public var isPrivate = false, indent = 0
    public static func == (a: Self, b: Self) -> Bool { a.label == b.label && a.value == b.value }
}

public struct InfoSection: Sendable, Identifiable, Equatable {
    public var id: String { title }
    public var title: String, symbol: String, rows: [InfoRow]
    /// Lists nearby or attached devices, whose names can identify people.
    public var namesDevices = false
}

public struct HealthFacts: Sendable, Equatable {
    public var smart: String?, batteryHealth: String?, batteryCapacity: String?, cycles: Int?
    public var fileVault: Bool?, sip: Bool?, gatekeeper: Bool?, firewall: Bool?, timeMachine: Bool?
    public var crashes: [String: Int] = [:], panics = 0, memoryKills = 0, sleepBlockers: [String] = []
    public init() {}
}

public enum SystemInfo {
    static let types = ["SPHardwareDataType", "SPSoftwareDataType", "SPMemoryDataType", "SPDisplaysDataType", "SPPowerDataType", "SPNVMeDataType", "SPUSBHostDataType",
                        "SPThunderboltDataType", "SPBluetoothDataType", "SPAudioDataType", "SPCameraDataType", "SPFirewallDataType", "SPPrintersDataType"]

    public static func load() async -> (sections: [InfoSection], facts: HealthFacts) {
        async let profile = Shell.run("/usr/sbin/system_profiler", ["-json", "-detailLevel", "full"] + types, timeout: 40)
        async let sip = Shell.run("/usr/bin/csrutil", ["status"]), vault = Shell.run("/usr/bin/fdesetup", ["status"]), gate = Shell.run("/usr/sbin/spctl", ["--status"])
        async let tm = Shell.run("/usr/bin/tmutil", ["destinationinfo"]), power = Shell.run("/usr/bin/pmset", ["-g"]), mdm = Shell.run("/usr/bin/profiles", ["status", "-type", "enrollment"]), ext = Shell.run("/usr/bin/systemextensionsctl", ["list"])
        var f = HealthFacts()
        func flag(_ s: String, _ yes: String, _ no: String) -> Bool? { s.contains(yes) ? true : s.contains(no) ? false : nil }
        f.sip = flag(await sip.output, "enabled", "disabled"); f.fileVault = flag(await vault.output, "FileVault is On", "FileVault is Off")
        f.gatekeeper = flag(await gate.output, "enabled", "disabled")
        let t = await tm; f.timeMachine = t.output.contains("ID") ? true : t.status == -1 ? nil : false
        if let l = await power.output.split(separator: "\n").first(where: { $0.contains("sleep prevented by") && $0.trimmingCharacters(in: .whitespaces).hasPrefix("sleep") }), let a = l.range(of: "prevented by ") {
            f.sleepBlockers = l[a.upperBound...].trimmingCharacters(in: [")", " "]).components(separatedBy: ", ")
        }
        (f.crashes, f.panics, f.memoryKills) = await Prober.offload { reports(since: .now.addingTimeInterval(-7 * 86400)) }
        let json = (try? JSONSerialization.jsonObject(with: Data(await profile.output.utf8))) as? [String: Any] ?? [:]
        var s = sections(json, &f)
        let enrol = await mdm.output, extensions = (await ext.output).split(separator: "\n").filter { $0.contains("[activated enabled]") }.compactMap { $0.split(separator: "\t").dropLast().last.map(String.init) }
        func state(_ b: Bool?) -> String { b.map { $0 ? "On" : "Off" } ?? "Unknown" }
        s.append(.init(title: "Security", symbol: "lock.shield", rows: [
            .init(label: "System Integrity Protection", value: state(f.sip)), .init(label: "FileVault", value: state(f.fileVault)), .init(label: "Gatekeeper", value: state(f.gatekeeper)), .init(label: "Firewall", value: state(f.firewall)),
            .init(label: "Device management", value: enrol.isEmpty ? "Unknown" : enrol.contains("MDM enrollment: Yes") ? "Enrolled" : "Not enrolled"),
            .init(label: "System extensions", value: extensions.isEmpty ? "None active" : extensions.joined(separator: ", "))]))
        return (s, f)
    }

    /// Turns names like "spdisplays_no_devices" into words.
    static func words(_ s: String) -> String {
        guard s.contains("_"), !s.contains(" ") else { return s }
        var p = s.split(separator: "_").map(String.init)
        if p.count > 1, p[0].hasPrefix("sp") || ["sppci", "attrib", "receptacle", "coreaudio"].contains(p[0]) { p.removeFirst() }
        let t = p.joined(separator: " ")
        return t.prefix(1).uppercased() + t.dropFirst()
    }

    static func sections(_ j: [String: Any], _ f: inout HealthFacts) -> [InfoSection] {
        typealias D = [String: Any]
        func items(_ t: String) -> [D] { j[t] as? [D] ?? [] }
        func text(_ d: D?, _ k: String) -> String? { d?[k].map { "\($0)" }.flatMap { $0.isEmpty ? nil : $0 } }
        func rows(_ d: D?, _ keys: [(String, String)], hidden: Set<String> = []) -> [InfoRow] { keys.compactMap { k, l in text(d, k).map { InfoRow(label: l, value: words($0), isPrivate: hidden.contains(k)) } } }
        var out: [InfoSection] = []
        func add(_ t: String, _ s: String, _ r: [InfoRow], names: Bool = false) { if !r.isEmpty { out.append(.init(title: t, symbol: s, rows: r, namesDevices: names)) } }

        let h = items("SPHardwareDataType").first
        var hw = rows(h, [("machine_name", "Model"), ("machine_model", "Model identifier"), ("model_number", "Part number"), ("chip_type", "Chip"), ("cpu_type", "Processor")])
        if let p = text(h, "number_processors") {   // "proc total:performance:efficiency"
            let n = p.replacingOccurrences(of: "proc ", with: "").split(separator: ":").compactMap { Int($0) }
            hw.append(.init(label: "CPU cores", value: "\(n.first ?? ProcessInfo.processInfo.processorCount)"))
            for (name, count) in Dictionary(grouping: Machine.cores, by: \.cluster).mapValues(\.count).sorted(by: { $0.key < $1.key }) where name != "Core" { hw.append(.init(label: "\(name) cores", value: "\(count)", indent: 1)) }
        }
        hw += rows(h, [("physical_memory", "Memory"), ("boot_rom_version", "Firmware"), ("activation_lock_status", "Activation Lock"), ("serial_number", "Serial number"), ("platform_UUID", "Hardware UUID"), ("provisioning_UDID", "Provisioning UDID")],
                   hidden: ["serial_number", "platform_UUID", "provisioning_UDID"])
        add("Hardware", "desktopcomputer", hw)

        var os = rows(items("SPSoftwareDataType").first, [("os_version", "Version"), ("kernel_version", "Kernel"), ("boot_volume", "Startup disk"), ("boot_mode", "Startup mode"), ("secure_vm", "Encrypted swap"), ("local_host_name", "Computer name"), ("user_name", "User")], hidden: ["local_host_name", "user_name"])
        if let b = Machine.bootTime { os.append(.init(label: "Started", value: b.formatted(date: .abbreviated, time: .shortened))) }
        os.append(.init(label: "Time zone", value: TimeZone.current.identifier)); os.append(.init(label: "Language", value: Locale.current.identifier))
        add("macOS", "apple.logo", os)

        let mem = items("SPMemoryDataType").first
        add("Memory", "memorychip", rows(mem, [("SPMemoryDataType", "Installed"), ("dimm_type", "Type"), ("dimm_manufacturer", "Manufacturer"), ("dimm_speed", "Speed")]))

        var gfx: [InfoRow] = []
        for g in items("SPDisplaysDataType") {
            gfx.append(.init(label: text(g, "sppci_model") ?? "GPU", value: text(g, "sppci_cores").map { "\($0) cores" } ?? "Graphics"))
            if let m = text(g, "spdisplays_mtlgpufamilysupport") { gfx.append(.init(label: "Metal", value: m.replacingOccurrences(of: "spdisplays_metal", with: "Metal "), indent: 1)) }
            for d in g["spdisplays_ndrvs"] as? [D] ?? [] {
                gfx.append(.init(label: words(text(d, "_name") ?? "Display"), value: text(d, "spdisplays_main") == "spdisplays_yes" ? "Main display" : "Display"))
                for (k, l) in [("_spdisplays_pixels", "Pixels"), ("_spdisplays_resolution", "Looks like"), ("spdisplays_connection_type", "Connection"), ("_spdisplays_display-year", "Made in")] { if let v = text(d, k), v != "0" { gfx.append(.init(label: l, value: words(v), indent: 1)) } }
                if let v = text(d, "_spdisplays_display-serial-number"), v != "0" { gfx.append(.init(label: "Serial number", value: v, isPrivate: true, indent: 1)) }
            }
        }
        add("Graphics and displays", "display", gfx)

        var pw: [InfoRow] = []
        for p in items("SPPowerDataType") {
            if let c = p["sppower_battery_charge_info"] as? D, let v = text(c, "sppower_battery_state_of_charge") {
                pw.append(.init(label: "Charge", value: "\(v)%" + (text(c, "sppower_battery_is_charging") == "TRUE" ? ", charging" : "")))
            }
            if let c = p["sppower_battery_health_info"] as? D {
                f.batteryHealth = text(c, "sppower_battery_health"); f.batteryCapacity = text(c, "sppower_battery_health_maximum_capacity"); f.cycles = text(c, "sppower_battery_cycle_count").flatMap { Int($0) }
                pw += rows(c, [("sppower_battery_health", "Condition"), ("sppower_battery_health_maximum_capacity", "Maximum capacity"), ("sppower_battery_cycle_count", "Charge cycles")])
            }
            for source in ["AC Power", "Battery Power"] { if let c = p[source] as? D {
                pw.append(.init(label: "On \(source == "AC Power" ? "power adapter" : "battery")", value: "Energy settings"))
                for (k, l, unit) in [("Display Sleep Timer", "Display sleep", true), ("System Sleep Timer", "System sleep", true), ("LowPowerMode", "Low Power Mode", false), ("Wake On LAN", "Wake for network", false)] {
                    if let v = text(c, k) { pw.append(.init(label: l, value: unit ? (v == "0" ? "Never" : "\(v) min") : v, indent: 1)) }
                }
            } }
        }
        if let a = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? D, let w = a[kIOPSPowerAdapterWattsKey] { pw.insert(.init(label: "Power adapter", value: "\(w) W"), at: 0) }
        if !f.sleepBlockers.isEmpty { pw.append(.init(label: "Keeping the Mac awake", value: f.sleepBlockers.joined(separator: ", "))) }
        add("Battery and power", "battery.75percent", pw)

        var st: [InfoRow] = []
        for c in items("SPNVMeDataType") { for d in c["_items"] as? [D] ?? [] {
            f.smart = text(d, "smart_status") ?? f.smart
            st.append(.init(label: text(d, "_name") ?? "Drive", value: text(d, "size") ?? ""))
            for (k, l) in [("smart_status", "SMART status"), ("spnvme_trim_support", "TRIM"), ("device_revision", "Firmware"), ("bsd_name", "Device")] { if let v = text(d, k) { st.append(.init(label: l, value: words(v), indent: 1)) } }
            if let v = text(d, "device_serial") { st.append(.init(label: "Serial number", value: v, isPrivate: true, indent: 1)) }
        } }
        for v in Machine.volumes() { st.append(.init(label: v.name, value: "\(v.available / 1_000_000_000) GB available of \(v.total / 1_000_000_000) GB, \(v.format)" + (v.isReadOnly ? ", read-only" : ""))) }
        add("Storage", "internaldrive", st)

        var usb: [InfoRow] = []
        func walk(_ d: D, _ depth: Int) {
            usb.append(.init(label: text(d, "_name") ?? "Device", value: [text(d, "USBDeviceKeyVendorName"), text(d, "USBDeviceKeyLinkSpeed"), text(d, "USBDeviceKeyPowerAllocation")].compactMap { $0 }.joined(separator: " · "), indent: depth))
            for x in d["_items"] as? [D] ?? [] { walk(x, depth + 1) }
        }
        for b in items("SPUSBHostDataType") { for x in b["_items"] as? [D] ?? [] { walk(x, 0) } }
        add("USB", "cable.connector.horizontal", usb.isEmpty ? [.init(label: "Devices", value: "None connected")] : usb, names: true)

        var tb: [InfoRow] = []
        for (n, b) in items("SPThunderboltDataType").enumerated() {
            let r = b["receptacle_1_tag"] as? D
            tb.append(.init(label: "Port \(text(r, "receptacle_id_key") ?? "\(n + 1)")", value: [text(r, "current_speed_key"), text(r, "receptacle_status_key").map { $0.contains("no_devices") ? "nothing connected" : "connected" }].compactMap { $0 }.joined(separator: ", ")))
            for x in b["_items"] as? [D] ?? [] { tb.append(.init(label: text(x, "_name") ?? "Device", value: text(x, "vendor_name_key") ?? "", indent: 1)) }
        }
        add("Thunderbolt", "bolt.horizontal", tb.sorted { $0.indent == 0 && $1.indent == 0 && $0.label < $1.label }, names: true)

        if let b = items("SPBluetoothDataType").first {
            let c = b["controller_properties"] as? D
            var r = [InfoRow(label: "Bluetooth", value: text(c, "controller_state") == "attrib_on" ? "On" : "Off")] + rows(c, [("controller_chipset", "Chipset"), ("controller_firmwareVersion", "Firmware")])
            for (k, l) in [("device_connected", "Connected"), ("device_not_connected", "Not connected")] { for e in b[k] as? [D] ?? [] { for (name, v) in e {
                r.append(.init(label: name, value: [l, text(v as? D, "device_minorType"), text(v as? D, "device_batteryLevelMain").map { "battery \($0)" }].compactMap { $0 }.joined(separator: ", ")))
            } } }
            add("Bluetooth", "dot.radiowaves.left.and.right", r, names: true)
        }

        var av: [InfoRow] = []
        for d in items("SPAudioDataType").flatMap({ $0["_items"] as? [D] ?? [] }) {
            let kind = [text(d, "coreaudio_device_input").map { "\($0) in" }, text(d, "coreaudio_device_output").map { "\($0) out" }, text(d, "coreaudio_device_srate").flatMap { Double($0) }.map { String(format: "%g kHz", $0 / 1000) }].compactMap { $0 }
            av.append(.init(label: text(d, "_name") ?? "Audio device", value: kind.joined(separator: ", ")))
        }
        for c in items("SPCameraDataType") { av.append(.init(label: text(c, "_name") ?? "Camera", value: "Camera")) }
        for p in items("SPPrintersDataType") { if let n = text(p, "_name"), text(p, "status") != nil || p.count > 1 { av.append(.init(label: n, value: "Printer")) } }
        add("Audio, cameras and printers", "speaker.wave.2", av, names: true)

        if let w = text(items("SPFirewallDataType").first, "spfirewall_globalstate") { f.firewall = !w.hasSuffix("allow_all") }
        return out
    }

    /// Crash, panic and low-memory reports macOS has kept. Reads only each file's first line.
    static func reports(since: Date) -> ([String: Int], Int, Int) {
        var crashes: [String: Int] = [:], panics = 0, kills = 0
        for dir in [NSHomeDirectory() + "/Library/Logs/DiagnosticReports", "/Library/Logs/DiagnosticReports"] {
            for u in (try? FileManager.default.contentsOfDirectory(at: URL(filePath: dir), includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
                let n = u.lastPathComponent
                guard n.hasSuffix(".ips") || n.hasSuffix(".panic"), let d = try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, d > since else { continue }
                if n.hasPrefix("JetsamEvent") { kills += 1; continue }
                if n.hasSuffix(".panic") || n.lowercased().hasPrefix("panic") || n.hasPrefix("Kernel") { panics += 1; continue }
                guard let h = try? FileHandle(forReadingFrom: u), let head = try? h.read(upToCount: 4096), let line = head.split(separator: 10).first,
                      let j = try? JSONSerialization.jsonObject(with: line) as? [String: Any], j["bug_type"] as? String == "309" else { continue }
                crashes[j["app_name"] as? String ?? n, default: 0] += 1
            }
        }
        return (crashes, panics, kills)
    }
}

public enum SystemHealth {
    public static func run(_ f: HealthFacts, snapshot s: SystemSnapshot?, startup: Volume?, lowDisk: Double, uptime: Double?) -> [Finding] {
        var out: [Finding] = []
        func add(_ t: String, _ v: String, _ st: LaneState, _ d: String) { out.append(.init(title: t, value: v, state: st, detail: d)) }
        if let v = startup {
            let gb = Double(v.available) / 1e9
            add("Startup disk space", String(format: "%.0f GB available", gb), gb < lowDisk / 2 ? .failed : gb < lowDisk ? .degraded : .ok, gb < lowDisk ? "Low space slows the Mac and can block updates. Empty the Trash and move large files elsewhere." : "Enough room for swap and updates.")
        }
        if let x = f.smart { add("Drive health", x, x == "Verified" ? .ok : .failed, x == "Verified" ? "The drive reports no failure (SMART)." : "The drive reports a problem. Back up now and arrange a repair.") }
        if let m = s?.memory {
            let swap = Double(m.swapUsed) / 1_073_741_824, total = Double(m.total) / 1_073_741_824, heavy = swap > total / 2
            add("Memory", (m.pressure == .normal ? "Normal" : m.pressure == .warning ? "Under pressure" : "Critical") + String(format: ", %.1f GB swap", swap), m.pressure == .critical ? .failed : m.pressure == .warning || heavy ? .degraded : .ok,
                m.pressure != .normal || heavy ? "Apps are using more than fits in \(Int(total)) GB, so macOS moves data to disk. Close large apps or browser tabs; the Memory screen lists the biggest." : "Memory is not limiting the Mac.")
        }
        if let t = s?.thermal { add("Heat", t == .nominal ? "Normal" : t == .fair ? "Slightly warm" : t == .serious ? "Hot" : "Very hot", t == .critical ? .failed : t == .serious ? .degraded : .ok, t == .serious || t == .critical ? "macOS is slowing the Mac to cool it. Check the CPU screen for busy processes and give it air." : "macOS is not slowing the Mac.") }
        if let c = s?.cpu, let l = c.load.last, c.load.count == 3 {
            let n = Double(ProcessInfo.processInfo.processorCount)
            add("CPU load", String(format: "%.1f over 15 min", l), l > n ? .degraded : .ok, l > n ? "More work is queued than \(Int(n)) cores can run at once. The CPU screen lists the busiest processes." : "Within what \(Int(n)) cores can handle.")
        }
        if let h = f.batteryHealth { add("Battery", [h, f.batteryCapacity, f.cycles.map { "\($0) cycles" }].compactMap { $0 }.joined(separator: ", "), h == "Good" || h == "Normal" ? .ok : .degraded, h == "Good" || h == "Normal" ? "Holding charge as designed." : "The battery holds less charge than when new. Apple can check or replace it.") }
        if f.panics > 0 { add("System crashes, 7 days", "\(f.panics)", .failed, "The whole Mac restarted because of a fault. Update macOS, and disconnect recently added hardware if it repeats.") } else { add("System crashes, 7 days", "0", .ok, "No kernel panic reports were found.") }
        let total = f.crashes.values.reduce(0, +), top = f.crashes.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.prefix(3).map { "\($0.key) (\($0.value))" }.joined(separator: ", ")
        add("App crashes, 7 days", "\(total)", total >= 5 ? .degraded : .ok, total == 0 ? "No app crash reports were found." : "\(top). Updating or reinstalling an app that keeps crashing often helps.")
        if f.memoryKills > 0 { add("Low-memory events, 7 days", "\(f.memoryKills)", .degraded, "macOS ran short of memory and closed background processes.") }
        if let u = uptime { let d = Int(u / 86400); add("Time since restart", d == 0 ? "Under a day" : "\(d) day\(d == 1 ? "" : "s")", d >= 30 ? .degraded : .ok, d >= 30 ? "A restart clears leaked memory and finishes pending updates." : "No restart needed on this account.") }
        if let b = f.timeMachine { add("Time Machine", b ? "Set up" : "Not set up", b ? .ok : .degraded, b ? "A backup disk is configured. This does not check when it last ran." : "No Time Machine disk is configured. Ignore this if you back up another way.") }
        if let v = f.fileVault { add("Disk encryption", v ? "On" : "Off", v ? .ok : .degraded, v ? "FileVault protects your files if the Mac is lost." : "Anyone with the Mac could read its files. Turn on FileVault in Privacy & Security.") }
        if f.sip == false { add("System Integrity Protection", "Off", .failed, "Core macOS protection is disabled.") }
        if f.gatekeeper == false { add("Gatekeeper", "Off", .degraded, "macOS is not checking downloaded apps.") }
        if let v = f.firewall { add("Firewall", v ? "On" : "Off", v ? .ok : .inactive, v ? "Unrequested incoming connections are filtered." : "This is the macOS default. Consider turning it on if you use public networks.") }
        if !f.sleepBlockers.isEmpty { add("Keeping the Mac awake", "\(f.sleepBlockers.count) process\(f.sleepBlockers.count == 1 ? "" : "es")", .inactive, f.sleepBlockers.joined(separator: ", ") + ". Normal during calls, playback or long tasks.") }
        return out
    }
}
