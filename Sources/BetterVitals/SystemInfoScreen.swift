import SwiftUI
import VitalsCore

/// Check results: a state, the measured value, and what it means.
struct FindingList: View {
    var findings: [Finding]
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(findings) { f in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Dot(color: f.state == .noData ? Theme.text3 : f.state.color)
                    Text(f.title).frame(width: 160, alignment: .leading)
                    Text(f.value).frame(width: 184, alignment: .leading).foregroundStyle(f.state == .degraded || f.state == .failed ? f.state.color : Theme.text)
                    Text(f.detail).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .font(Theme.num).padding(.vertical, 6).textSelection(.enabled)
                .accessibilityElement(children: .combine).accessibilityValue(f.state.title)
                Divider().overlay(Theme.line)
            }
        }
    }
}

struct SystemInfoScreen: View {
    @Environment(Monitor.self) private var monitor
    @AppStorage("system.tab") private var tab = 0
    @State private var section: String?
    @State private var search = ""
    @State private var reveal = false

    var body: some View {
        let m = monitor
        Page(title: "System Info", subtitle: "\(Machine.chip) · macOS \(ProcessInfo.processInfo.operatingSystemVersion.majorVersion).\(ProcessInfo.processInfo.operatingSystemVersion.minorVersion)" + (m.systemInfoDate.map { " · read \(Fmt.stamp($0))" } ?? ""), scrolls: false) {
            HStack(spacing: 10) {
                Picker("", selection: $tab) { Text("Health checks").tag(0); Text("Details").tag(1) }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Button(m.isLoadingSystem ? "Reading…" : "Refresh") { Task { await m.loadSystemInfo() } }.disabled(m.isLoadingSystem)
            }.controlSize(.small)
        } content: {
            if m.systemInfo.isEmpty { ProgressView("Reading system information…").controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if tab == 0 {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        FindingList(findings: m.healthFindings)
                        Note(text: "Memory, heat and load are live. The rest was read when shown above. macOS offers no public API for temperatures or fan speeds.").padding(.vertical, 12)
                    }.padding(.horizontal, 20).padding(.top, 6)
                }
            } else { details(m.systemInfo) }
        }
        .task { if m.systemInfoDate.map({ $0.timeIntervalSinceNow < -600 }) ?? true { await m.loadSystemInfo() } }
    }

    private func details(_ all: [InfoSection]) -> some View {
        let current = section.flatMap { s in all.first { $0.title == s } } ?? all[0]
        let hits = search.isEmpty ? [current] : all.compactMap { s in
            var s = s; s.rows = s.rows.filter { ($0.label + " " + ($0.isPrivate && !reveal ? "" : $0.value)).localizedCaseInsensitiveContains(search) }; return s.rows.isEmpty ? nil : s
        }
        return HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(all) { s in
                        let on = search.isEmpty && s.title == current.title
                        Button { section = s.title; search = "" } label: {
                            HStack(spacing: 8) { Image(systemName: s.symbol).frame(width: 18).foregroundStyle(on ? Theme.cyan : Theme.text2); Text(s.title).foregroundStyle(on ? Theme.text : Theme.text2); Spacer(minLength: 0) }
                                .font(Theme.body).padding(.horizontal, 8).frame(height: 25).background(on ? Theme.raised : .clear, in: .rect(cornerRadius: 5)).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
                    }
                }.padding(8)
            }.frame(width: 212).background(Theme.panel)
            Rectangle().fill(Theme.line).frame(width: 1)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 12) {
                    TextField("Search all details", text: $search).textFieldStyle(.roundedBorder).frame(width: 220)
                    Toggle("Show serial numbers and names", isOn: $reveal).toggleStyle(.checkbox)
                    Spacer()
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(hits.map { s in s.title + "\n" + s.rows.map { String(repeating: "  ", count: $0.indent + 1) + $0.label + ": " + ($0.isPrivate && !reveal ? "hidden" : $0.value) }.joined(separator: "\n") }.joined(separator: "\n\n"), forType: .string)
                    }
                }.controlSize(.small).padding(.vertical, 10)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if hits.isEmpty { Text("No matches").font(Theme.body).foregroundStyle(Theme.text3).padding(.top, 8) }
                        ForEach(hits) { s in
                            Text(s.title).font(Theme.section).padding(.top, 8).padding(.bottom, 6)
                            ForEach(s.rows) { r in
                                HStack(alignment: .firstTextBaseline, spacing: 12) {
                                    Text(r.label).foregroundStyle(r.indent == 0 ? Theme.text : Theme.text2).padding(.leading, Double(r.indent) * 16).frame(width: 280, alignment: .leading)
                                    if r.isPrivate && !reveal { Text("Hidden").foregroundStyle(Theme.text3) } else { Text(r.value.orDash).foregroundStyle(r.indent == 0 ? Theme.text : Theme.text2).textSelection(.enabled) }
                                    Spacer(minLength: 0)
                                }.font(Theme.num).padding(.vertical, 4)
                                Divider().overlay(Theme.line.opacity(0.6))
                            }
                        }
                    }.padding(.bottom, 16)
                }
            }.padding(.horizontal, 20)
        }
    }
}
