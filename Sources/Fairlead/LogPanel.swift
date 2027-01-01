import SwiftUI
import AppKit
import FairleadKit

extension AppModel {
    func toggleLog() { withAnimation(.snappy) { showsLog.toggle() } }
}

/// What happened since the app started, below the sessions.
struct LogPanel: View {
    @Environment(AppModel.self) private var model
    @AppStorage("logPanelHeight") private var height = 190.0
    @ViewState private var level = ActivityEvent.Level.info
    @ViewState private var selection: Set<Int> = []

    var body: some View {
        let entries = model.log.entries(from: level)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Activity").font(.app(.headline))
                Picker("Show", selection: $level) {
                    Text("Everything").tag(ActivityEvent.Level.info)
                    Text("Warnings and errors").tag(ActivityEvent.Level.warning)
                    Text("Errors").tag(ActivityEvent.Level.error)
                }
                .labelsHidden().fixedSize()
                Spacer()
                Button(chosen(entries).isEmpty ? "Copy All" : "Copy Selected") { copy(entries) }.disabled(entries.isEmpty)
                Button("Clear") { model.log.clear(); selection = [] }.disabled(model.log.entries.isEmpty)
                IconButton("Hide Activity Log (⇧⌘L)", "xmark") { model.toggleLog() }
            }
            .controlSize(.small).padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 6)
            .overlay(alignment: .top) { ResizeHandle(axis: .vertical, value: $height, range: 120...420, inverted: true) }
            Divider()
            if let problem = model.log.fileProblem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").font(.app(.callout)).foregroundStyle(Color.caution)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 6)
            }
            ScrollViewReader { scroll in
                List(entries, selection: $selection) { LogRow(entry: $0).listRowSeparator(.hidden) }
                    .scrollContentBackground(.hidden)
                    .environment(\.defaultMinListRowHeight, 22)
                    .onCopyCommand { [NSItemProvider(object: text(entries) as NSString)] }
                    .onAppear { if let last = entries.last { scroll.scrollTo(last.id, anchor: .bottom) } }
                    .onChange(of: entries.last?.id) { _, last in if let last { scroll.scrollTo(last, anchor: .bottom) } }
            }
            .overlay { if entries.isEmpty { Text("Nothing to show").foregroundStyle(.secondary) } }
        }
        .frame(height: height)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(.rect(cornerRadius: Metrics.panelRadius))
    }

    private func chosen(_ entries: [ActivityLog.Entry]) -> [ActivityLog.Entry] { entries.filter { selection.contains($0.id) } }

    private func text(_ entries: [ActivityLog.Entry]) -> String {
        let chosen = chosen(entries)
        return (chosen.isEmpty ? entries : chosen).map(\.line).joined(separator: "\n")
    }

    private func copy(_ entries: [ActivityLog.Entry]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text(entries), forType: .string)
    }
}

private struct LogRow: View {
    let entry: ActivityLog.Entry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(color).frame(width: 16).accessibilityLabel(entry.level.label)
            Text(entry.date, format: .dateTime.hour().minute().second()).monospacedDigit().foregroundStyle(.secondary)
            Text(entry.text).lineLimit(2).help(entry.text)
        }
        .font(.app(.callout))
    }

    private var symbol: String {
        switch entry.level { case .info: "info.circle"; case .warning: "exclamationmark.triangle.fill"; case .error: "xmark.octagon.fill" }
    }
    private var color: Color {
        switch entry.level { case .info: .secondary; case .warning: .caution; case .error: .red }
    }
}
