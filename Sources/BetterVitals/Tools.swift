import SwiftUI
import UniformTypeIdentifiers
import VitalsCore

struct ToolError: Error { let message: String; init(_ m: String) { message = m } }

struct ToolField: Identifiable {
    enum Kind { case text(String), choice([String]), toggle }
    var id: String, label: String, kind: Kind, initial = "", wide = false
}

struct ToolSpec: Identifiable {
    var id: String, name: String, group: String, summary: String, path: String
    var fields: [ToolField] = []
    var note: String?
    /// Builds an argument array. Values never reach a shell.
    var build: ([String: String]) throws -> [String]
}

private typealias V = [String: String]

/// Accepts names and addresses only, so a value can never be read as an option.
private func host(_ v: V, _ k: String = "host") throws -> String {
    let s = (v[k] ?? "").trimmingCharacters(in: .whitespaces)
    guard !s.isEmpty else { throw ToolError("Enter a host name or address.") }
    guard s.wholeMatch(of: /[A-Za-z0-9_:][A-Za-z0-9._:%\/-]*/) != nil else { throw ToolError("“\(s)” is not a valid host name or address.") }
    return s
}
private func number(_ v: V, _ k: String, _ r: ClosedRange<Int>, _ label: String) throws -> String {
    guard let n = Int((v[k] ?? "").trimmingCharacters(in: .whitespaces)), r.contains(n) else { throw ToolError("\(label) must be a number from \(r.lowerBound) to \(r.upperBound).") }
    return "\(n)"
}
private func on(_ v: V, _ k: String) -> Bool { v[k] == "1" }

enum Toolbox {
    static let target = ToolField(id: "host", label: "Host", kind: .text("example.com or 1.1.1.1"), wide: true)
    static let types = ["A", "AAAA", "CNAME", "MX", "NS", "PTR", "SOA", "SRV", "TXT", "CAA", "HTTPS", "ANY"]
    static let server = ToolField(id: "server", label: "Server", kind: .text("System default"))

    static let all: [ToolSpec] = [
        .init(id: "ping", name: "ping", group: "Reachability", summary: "Round-trip time and loss", path: "/sbin/ping", fields: [
            target, .init(id: "count", label: "Count", kind: .text("10"), initial: "10"), .init(id: "interval", label: "Interval (s)", kind: .choice(["0.2", "0.5", "1", "2"]), initial: "1"),
            .init(id: "size", label: "Payload (bytes)", kind: .text("56"), initial: "56"), .init(id: "df", label: "Don't fragment", kind: .toggle), .init(id: "v6", label: "IPv6", kind: .toggle),
        ], note: "For path MTU: set Don't fragment and raise the payload. IPv4 adds 28 bytes of headers.") { v in
            let c = try number(v, "count", 1...10000, "Count"), s = try number(v, "size", 0...65000, "Payload"), h = try host(v)
            return ["-c", c, "-i", v["interval"] ?? "1", "-s", s] + (on(v, "df") ? ["-D"] : []) + [h]
        },
        .init(id: "traceroute", name: "traceroute", group: "Reachability", summary: "Hop-by-hop path", path: "/usr/sbin/traceroute", fields: [
            target, .init(id: "hops", label: "Max hops", kind: .text("30"), initial: "30"), .init(id: "probes", label: "Probes per hop", kind: .choice(["1", "2", "3"]), initial: "2"),
            .init(id: "names", label: "Resolve names", kind: .toggle), .init(id: "asn", label: "Show AS numbers", kind: .toggle), .init(id: "v6", label: "IPv6", kind: .toggle),
        ]) { v in
            (on(v, "names") ? [] : ["-n"]) + (on(v, "asn") && !on(v, "v6") ? ["-a"] : []) + ["-m", try number(v, "hops", 1...64, "Max hops"), "-q", v["probes"] ?? "2", "-w", "2", try host(v)]
        },
        .init(id: "tcp", name: "TCP port test", group: "Reachability", summary: "Can a port be opened?", path: "/usr/bin/nc", fields: [target, .init(id: "ports", label: "Port or range", kind: .text("443 or 8000-8010"), initial: "443")]) { v in
            let p = (v["ports"] ?? "").trimmingCharacters(in: .whitespaces)
            let n = p.split(separator: "-", omittingEmptySubsequences: false).map { Int($0) ?? -1 }
            guard (1...2).contains(n.count), n.allSatisfy((1...65535).contains), n[0] <= n[n.count - 1] else { throw ToolError("Enter a port from 1 to 65535, or a range like 8000-8010.") }
            guard n[n.count - 1] - n[0] < 200 else { throw ToolError("Test at most 200 ports at a time.") }
            return ["-z", "-v", "-n", "-G", "2", "-w", "2"].filter { $0 != "-n" } + [try host(v), p]
        },
        .init(id: "route", name: "route get", group: "Reachability", summary: "Which path a destination uses", path: "/sbin/route", fields: [target, .init(id: "v6", label: "IPv6", kind: .toggle)]) { v in
            ["-n", "get"] + (on(v, "v6") ? ["-inet6"] : []) + [try host(v)]
        },
        .init(id: "quality", name: "networkQuality", group: "Reachability", summary: "Capacity and responsiveness", path: "/usr/bin/networkQuality", fields: [.init(id: "seq", label: "Test directions separately", kind: .toggle)],
              note: "Transfers a large amount of data to and from Apple's servers.") { v in ["-v"] + (on(v, "seq") ? ["-s"] : []) },

        .init(id: "dig", name: "dig", group: "DNS", summary: "Full DNS query and response", path: "/usr/bin/dig", fields: [
            .init(id: "host", label: "Name", kind: .text("example.com"), wide: true), .init(id: "type", label: "Type", kind: .choice(types), initial: "A"), server,
            .init(id: "trace", label: "Trace from root", kind: .toggle), .init(id: "short", label: "Short", kind: .toggle), .init(id: "tcp", label: "Use TCP", kind: .toggle),
            .init(id: "dnssec", label: "DNSSEC", kind: .toggle), .init(id: "reverse", label: "Reverse lookup", kind: .toggle),
        ]) { v in
            let s = (v["server"] ?? "").isEmpty ? [] : ["@" + (try host(v, "server"))]
            let name = try host(v)
            return s + (on(v, "reverse") ? ["-x", name] : [name, v["type"] ?? "A"]) + [("trace", "+trace"), ("short", "+short"), ("tcp", "+tcp"), ("dnssec", "+dnssec")].filter { on(v, $0.0) }.map(\.1) + ["+time=3", "+tries=2"]
        },
        .init(id: "nslookup", name: "nslookup", group: "DNS", summary: "Simple name lookup", path: "/usr/bin/nslookup", fields: [.init(id: "host", label: "Name or address", kind: .text("example.com"), wide: true), .init(id: "type", label: "Type", kind: .choice(types), initial: "A"), server]) { v in
            ["-type=\(v["type"] ?? "A")", "-timeout=3", try host(v)] + ((v["server"] ?? "").isEmpty ? [] : [try host(v, "server")])
        },
        .init(id: "host", name: "host", group: "DNS", summary: "Compact lookup", path: "/usr/bin/host", fields: [.init(id: "host", label: "Name or address", kind: .text("example.com"), wide: true), server, .init(id: "all", label: "Verbose, all records", kind: .toggle)]) { v in
            (on(v, "all") ? ["-a"] : []) + ["-W", "3", try host(v)] + ((v["server"] ?? "").isEmpty ? [] : [try host(v, "server")])
        },
        .init(id: "dscache", name: "System resolver", group: "DNS", summary: "What apps on this Mac get", path: "/usr/bin/dscacheutil", fields: [.init(id: "host", label: "Name", kind: .text("example.com"), wide: true)],
              note: "Uses the macOS resolver, including its cache, split DNS and hosts file. dig bypasses those.") { v in ["-q", "host", "-a", "name", try host(v)] },
        .init(id: "whois", name: "whois", group: "DNS", summary: "Registration details", path: "/usr/bin/whois", fields: [.init(id: "host", label: "Domain or address", kind: .text("example.com"), wide: true)]) { v in [try host(v)] },

        .init(id: "http", name: "HTTP timing", group: "Services", summary: "DNS, connect, TLS and first byte", path: "/usr/bin/curl", fields: [.init(id: "url", label: "URL", kind: .text("https://example.com"), wide: true), .init(id: "head", label: "Show headers", kind: .toggle)]) { v in
            let s = (v["url"] ?? "").trimmingCharacters(in: .whitespaces)
            guard let u = URL(string: s), ["http", "https"].contains(u.scheme?.lowercased() ?? ""), u.host() != nil else { throw ToolError("Enter a full http or https URL.") }
            return ["-sS", "-o", "/dev/null", "--max-time", "20"] + (on(v, "head") ? ["-D", "-"] : []) + ["-w", "status      %{http_code} (HTTP/%{http_version})\nremote      %{remote_ip}:%{remote_port}\ndns         %{time_namelookup} s\nconnect     %{time_connect} s\ntls         %{time_appconnect} s\nfirst byte  %{time_starttransfer} s\ntotal       %{time_total} s\nsize        %{size_download} bytes\n", "--url", s]
        },
        .init(id: "tls", name: "TLS certificate", group: "Services", summary: "Handshake and chain", path: "/usr/bin/openssl", fields: [target, .init(id: "port", label: "Port", kind: .text("443"), initial: "443")]) { v in
            let h = try host(v)
            return ["s_client", "-connect", "\(h):\(try number(v, "port", 1...65535, "Port"))", "-servername", h, "-showcerts"]
        },

        .init(id: "netstat", name: "Connections", group: "This Mac", summary: "Open sockets", path: "/usr/sbin/netstat", fields: [.init(id: "proto", label: "Protocol", kind: .choice(["tcp", "udp"]), initial: "tcp"), .init(id: "listen", label: "Include listening", kind: .toggle)]) { v in ["-n", "-p", v["proto"] ?? "tcp"] + (on(v, "listen") ? ["-a"] : []) },
        .init(id: "arp", name: "ARP table", group: "This Mac", summary: "IPv4 neighbours", path: "/usr/sbin/arp") { _ in ["-a", "-n"] },
        .init(id: "ndp", name: "NDP table", group: "This Mac", summary: "IPv6 neighbours", path: "/usr/sbin/ndp") { _ in ["-a", "-n"] },
        .init(id: "ifconfig", name: "ifconfig", group: "This Mac", summary: "Raw interface state", path: "/sbin/ifconfig", fields: [.init(id: "iface", label: "Interface", kind: .text("All"))]) { v in (v["iface"] ?? "").isEmpty ? ["-a"] : [try host(v, "iface")] },
        .init(id: "dhcp", name: "DHCP lease", group: "This Mac", summary: "Options from the DHCP server", path: "/usr/sbin/ipconfig", fields: [.init(id: "iface", label: "Interface", kind: .text("en0"), initial: "en0")]) { v in ["getpacket", try host(v, "iface")] },
        .init(id: "order", name: "Service order", group: "This Mac", summary: "Which interface macOS prefers", path: "/usr/sbin/networksetup") { _ in ["-listnetworkserviceorder"] },
        .init(id: "proxy", name: "Proxy settings", group: "This Mac", summary: "Proxies in effect", path: "/usr/sbin/scutil") { _ in ["--proxy"] },
        .init(id: "lsof", name: "Listening apps", group: "This Mac", summary: "Which of your processes accept connections", path: "/usr/sbin/lsof",
              note: "Shows your own processes. macOS hides those of other users.") { _ in ["-nP", "-iTCP", "-sTCP:LISTEN"] },
        .init(id: "log", name: "System log", group: "System", summary: "Recent log messages", path: "/usr/bin/log", fields: [
            .init(id: "minutes", label: "Minutes back", kind: .text("5"), initial: "5"), .init(id: "process", label: "Process (optional)", kind: .text("WindowServer")), .init(id: "all", label: "Include routine messages", kind: .toggle),
        ], note: "Errors and faults only unless routine messages are included. Many logged errors are harmless.") { v in
            let p = (v["process"] ?? "").trimmingCharacters(in: .whitespaces)
            guard p.wholeMatch(of: /[A-Za-z0-9 ._()-]*/) != nil else { throw ToolError("Enter a plain process name.") }
            let rules = (on(v, "all") ? [] : ["messageType >= error"]) + (p.isEmpty ? [] : ["process == \"\(p)\""])
            guard !rules.isEmpty else { throw ToolError("Enter a process name to include routine messages.") }
            return ["show", "--style", "compact", "--last", "\(try number(v, "minutes", 1...120, "Minutes"))m", "--predicate", rules.joined(separator: " AND ")]
        },
        .init(id: "sample", name: "Sample a process", group: "System", summary: "What a busy or stuck process is doing", path: "/usr/bin/sample", fields: [.init(id: "pid", label: "PID", kind: .text("From the Processes screen"), wide: true), .init(id: "seconds", label: "Seconds", kind: .choice(["1", "3", "5"]), initial: "3")],
              note: "Works for your own processes.") { v in [try number(v, "pid", 1...999_999, "PID"), v["seconds"] ?? "3", "-file", "/dev/stdout"] },
        .init(id: "assertions", name: "Sleep blockers", group: "System", summary: "What keeps the Mac or display awake", path: "/usr/bin/pmset") { _ in ["-g", "assertions"] },
        .init(id: "diskinfo", name: "Startup disk", group: "System", summary: "Volume details", path: "/usr/sbin/diskutil") { _ in ["info", "/"] },
        .init(id: "apfs", name: "APFS layout", group: "System", summary: "Containers, volumes and space", path: "/usr/sbin/diskutil") { _ in ["apfs", "list"] },
        .init(id: "vmstat", name: "vm_stat", group: "System", summary: "Virtual memory counters", path: "/usr/bin/vm_stat") { _ in ["-c", "10", "1"] },
        .init(id: "iostat", name: "iostat", group: "System", summary: "Disk and CPU activity", path: "/usr/sbin/iostat") { _ in ["-d", "-C", "-w", "1", "-c", "10"] },

        .init(id: "capture", name: "Packet capture", group: "Capture", summary: "tcpdump on one interface", path: "/usr/sbin/tcpdump", fields: [
            .init(id: "iface", label: "Interface", kind: .text("en0"), initial: "en0"), .init(id: "count", label: "Packets", kind: .text("100"), initial: "100"),
            .init(id: "filter", label: "BPF filter", kind: .text("port 53 or icmp"), wide: true), .init(id: "save", label: "Save as pcap", kind: .toggle),
        ], note: "Captures can contain private data. Files stay where you save them.") { v in
            guard access("/dev/bpf0", R_OK) == 0 else { throw ToolError("This user cannot open capture devices. Installing Wireshark's ChmodBPF helper grants access, or run tcpdump with sudo in Terminal.") }
            let f = (v["filter"] ?? "").split(separator: " ").map(String.init)
            guard !f.contains(where: { $0.hasPrefix("-") }) else { throw ToolError("A filter cannot contain options.") }
            return ["-i", try host(v, "iface"), "-n", "-l", "-c", try number(v, "count", 1...1_000_000, "Packets")] + (v["file"].map { ["-w", $0] } ?? []) + f
        },
    ]
    static let groups = ["Reachability", "DNS", "Services", "This Mac", "System", "Capture"]
}

/// One running tool with streamed output. Kept in the navigator so output survives switching screens.
@Observable final class ToolSession {
    var selected = "ping"
    var values: [String: [String: String]] = [:]
    private(set) var output = ""
    private(set) var command = ""
    private(set) var isRunning = false
    private(set) var status = ""
    @ObservationIgnored private var process: Process?
    static let limit = 2_000_000

    func value(_ t: ToolSpec) -> [String: String] {
        var v = Dictionary(uniqueKeysWithValues: t.fields.map { ($0.id, $0.initial) })
        v.merge(values[t.id] ?? [:]) { $1 }
        return v
    }

    func run(_ t: ToolSpec) {
        guard !isRunning else { return }
        var v = value(t)
        if t.id == "capture", v["save"] == "1" {
            let p = NSSavePanel()
            p.nameFieldStringValue = "capture-\(Date.now.formatted(.iso8601.year().month().day())).pcap"
            guard p.runModal() == .OK, let u = p.url else { return }
            v["file"] = u.path
        }
        var path = t.path
        if v["v6"] == "1", t.id == "ping" { path = "/sbin/ping6" }
        if v["v6"] == "1", t.id == "traceroute" { path = "/usr/sbin/traceroute6" }
        let args: [String]
        do { args = try t.build(v) } catch { status = (error as? ToolError)?.message ?? "\(error)"; return }

        command = ([(path as NSString).lastPathComponent] + args.map { $0.contains(where: { " \n%{".contains($0) }) ? "'\($0.replacingOccurrences(of: "\n", with: "\\n"))'" : $0 }).joined(separator: " ")
        output = ""; status = "Running"
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(filePath: path)
        p.arguments = args
        p.standardOutput = pipe; p.standardError = pipe; p.standardInput = FileHandle.nullDevice
        let start = Date.now
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty else { h.readabilityHandler = nil; return }
            let s = String(decoding: d, as: UTF8.self)
            Task { @MainActor in self?.append(s) }
        }
        p.terminationHandler = { [weak self] p in
            let code = p.terminationStatus, killed = p.terminationReason == .uncaughtSignal
            Task { @MainActor in
                self?.isRunning = false; self?.process = nil
                self?.status = (killed ? "Stopped" : code == 0 ? "Finished" : "Exited with code \(code)") + " after \(Fmt.duration(Date.now.timeIntervalSince(start)))"
            }
        }
        do { try p.run(); process = p; isRunning = true } catch { status = "Could not start: \(error.localizedDescription)" }
    }

    private func append(_ s: String) {
        output += s
        if output.count > Self.limit { stop(); output += "\n[Output limit reached; stopped]\n" }
    }

    /// SIGINT first, so ping and tcpdump print their summaries.
    func stop() { process?.interrupt() }
}

struct ToolsScreen: View {
    @Bindable var session: ToolSession
    @Environment(Monitor.self) private var monitor

    var body: some View {
        let t = Toolbox.all.first { $0.id == session.selected } ?? Toolbox.all[0]
        Page(title: "Tools", subtitle: "Standard macOS utilities, run with your own privileges", scrolls: false) { EmptyView() } content: {
            HStack(spacing: 0) {
                list
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) { Text(t.name).font(.system(size: 15, weight: .semibold)); Text(t.summary).font(Theme.body).foregroundStyle(Theme.text2) }
                    form(t)
                    if let n = t.note { Note(text: n) }
                    HStack(spacing: 10) {
                        if session.isRunning { Button("Stop") { session.stop() }.keyboardShortcut(".") }
                        else { Button("Run") { session.run(t) }.buttonStyle(.borderedProminent).keyboardShortcut(.return) }
                        Text(session.status).font(Theme.body).foregroundStyle(Theme.text2).lineLimit(2)
                        Spacer()
                        Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString("$ \(session.command)\n\(session.output)", forType: .string) }.disabled(session.output.isEmpty)
                        Button("Save…") { save() }.disabled(session.output.isEmpty)
                    }
                    if !session.command.isEmpty { Text("$ " + session.command).font(Theme.mono).foregroundStyle(Theme.text2).lineLimit(2).textSelection(.enabled) }
                    LogView(text: session.output).overlay {
                        if session.output.isEmpty { Text(session.isRunning ? "Waiting for output" : "Output appears here").font(Theme.body).foregroundStyle(Theme.text3) }
                    }
                }
                .padding(20)
            }
        }
    }

    private var list: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Toolbox.groups, id: \.self) { g in
                    Text(g).font(Theme.small).foregroundStyle(Theme.text3).padding(.leading, 10).padding(.top, 12).padding(.bottom, 3)
                    ForEach(Toolbox.all.filter { $0.group == g }) { t in
                        Button { session.selected = t.id } label: {
                            Text(t.name).font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).frame(height: 24)
                                .background(session.selected == t.id ? Theme.raised : .clear, in: .rect(cornerRadius: 4)).contentShape(Rectangle())
                        }.buttonStyle(.plain).help(t.summary)
                    }
                }
            }.padding(8)
        }
        .frame(width: 170).background(Theme.panel).overlay(alignment: .trailing) { Rectangle().fill(Theme.line).frame(width: 1) }
    }

    private func form(_ t: ToolSpec) -> some View {
        let inputs = t.fields.filter { if case .toggle = $0.kind { false } else { true } }, toggles = t.fields.filter { if case .toggle = $0.kind { true } else { false } }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                ForEach(inputs) { f in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(f.label).font(Theme.small).foregroundStyle(Theme.text2)
                        switch f.kind {
                        case .choice(let c): Picker(f.label, selection: bind(t, f)) { ForEach(c, id: \.self) { Text($0).tag($0) } }.labelsHidden().fixedSize()
                        case .text(let p): TextField(f.label, text: bind(t, f), prompt: Text(p)).labelsHidden().textFieldStyle(.roundedBorder).frame(width: f.wide ? 280 : 130).onSubmit { session.run(t) }
                        case .toggle: EmptyView()
                        }
                    }
                }
            }
            if !toggles.isEmpty {
                HStack(spacing: 16) { ForEach(toggles) { f in Toggle(f.label, isOn: Binding(get: { bind(t, f).wrappedValue == "1" }, set: { bind(t, f).wrappedValue = $0 ? "1" : "0" })).toggleStyle(.checkbox) } }.font(Theme.body)
            }
            if t.fields.contains(where: { $0.id == "host" }) {
                HStack(spacing: 6) {
                    Text("Use").font(Theme.small).foregroundStyle(Theme.text3)
                    ForEach(monitor.prefs.targets.filter(\.enabled)) { p in
                        if let a = monitor.address(of: p).0 { Button("\(p.name) \(a)") { session.values[t.id, default: [:]]["host"] = a }.controlSize(.mini) }
                    }
                }
            }
        }
    }

    private func bind(_ t: ToolSpec, _ f: ToolField) -> Binding<String> {
        Binding(get: { session.values[t.id]?[f.id] ?? f.initial }, set: { session.values[t.id, default: [:]][f.id] = $0 })
    }

    private func save() {
        let p = NSSavePanel()
        p.allowedContentTypes = [.plainText]
        p.nameFieldStringValue = "\(session.selected).txt"
        if p.runModal() == .OK, let u = p.url { try? "$ \(session.command)\n\(session.output)".write(to: u, atomically: true, encoding: .utf8) }
    }
}
