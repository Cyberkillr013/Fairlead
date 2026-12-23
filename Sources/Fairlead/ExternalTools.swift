import SwiftUI
import AppKit
import UniformTypeIdentifiers
import FairleadKit

extension AppModel {
    private func hasSession(_ item: Item) -> Bool {
        // Remote desktops are tabs without a session object until milestone 6.
        ssh[item.id] != nil || item.kind == .rdp && layout.openTabs.contains(item.id) && !tools.isBusy(item.id) && tools.gate(item.id) == nil
    }

    /// Whether a connection can open right now. If its tools have to run first, this
    /// starts them and calls `connect` again afterwards.
    func toolsReady(for item: Item) -> Bool {
        let id = item.id
        if tools.takePass(id) || hasSession(item) || isQuick(id) { return true }
        if tools.isBusy(id) { openTab(id); return false }
        do {
            let settings = try connectionSettings(item), names = ToolNames(settings)
            guard !names.isEmpty else { tools.cancel(id); return true }
            let waits = tools.store.named(names.before)?.waitsForExit == true
            let current = tools.begin(id, waitingFor: waits ? names.before : nil)
            if waits { openTab(id) }
            Task {
                switch await tools.prepare(item, settings: settings, current: current) {
                case .connect:
                    connect(id)
                    // Refused after all, so what the first tool set up isn't needed.
                    if !hasSession(item) { tools.finish(id); layout.close(id) }
                case .replaced: layout.close(id)
                case .stopped: if tools.gate(id) != nil, !tools.isBusy(id) { openTab(id) }
                }
            }
        } catch { notice = Notice(title: "No connection was made", text: userMessage(error)) }
        return false
    }

    func runTool(_ name: String, for id: String) {
        guard let item = library[id], let tool = tools.store.named(name) else { return }
        do { try tools.run(tool, for: item, settings: connectionSettings(item)) } catch {
            notice = Notice(title: "\(name) didn't run", text: userMessage(error))
        }
    }
}

/// Stands in for a session while a tool runs first, or says why there is none.
struct ToolGateView: View {
    let item: Item, gate: ToolRunner.Gate
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 14) {
            switch gate {
            case .running(let tool):
                ProgressView().controlSize(.large)
                Text("Waiting for \(tool)").font(.title3.weight(.medium))
                Text("\(item.name) connects when it is done.").foregroundStyle(.secondary)
                Button("Cancel") { model.closeSession(item.id) }
            case .failed(let message):
                Image(systemName: "wrench.and.screwdriver").font(.system(size: 34, weight: .light)).foregroundStyle(Color.caution)
                Text("Not connected").font(.title3.weight(.medium))
                Text(message).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 440).textSelection(.enabled)
                HStack {
                    Button("Close") { model.closeSession(item.id) }
                    Button("Try Again") { model.connect(item.id) }.buttonStyle(.borderedProminent).tint(.accentFill)
                }
            }
        }
        .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// The list of tools in Settings.
struct ToolSettingsView: View {
    let model: AppModel
    @ViewState private var editing: ExternalTool?
    @ViewState private var problem = ""

    private var store: ToolStore { model.tools.store }

    var body: some View {
        Form {
            if let damage = store.problem {
                Section {
                    Label(damage, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.caution)
                    Button("Set the File Aside and Start Empty") { attempt { try store.setAside() } }
                }
            }
            Section {
                if store.tools.isEmpty {
                    Text("No tools yet").foregroundStyle(.secondary)
                } else {
                    ForEach(store.tools) { tool in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(tool.name)
                                Text(([tool.program] + tool.arguments).joined(separator: " ")).font(.callout).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            Button("Edit…") { editing = tool }
                            Button("Delete", systemImage: "trash", role: .destructive) { attempt { try store.save(store.tools.filter { $0.id != tool.id }) } }
                                .labelStyle(.iconOnly).help("Delete \(tool.name)")
                        }
                    }
                }
                HStack {
                    Button("Add Tool…") { editing = ExternalTool() }.disabled(store.problem != nil)
                    if !problem.isEmpty { Text(problem).font(.callout).foregroundStyle(.red) }
                }
            } header: { Text("External tools") } footer: {
                Text("Run a tool from a connection's context menu, or choose one under Edit, More to run it before connecting, after disconnecting or instead of the built-in session. Imported connections can name a tool but never bring one along.")
                    .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .sheet(item: $editing) { ToolEditor(tool: $0, store: store) }
    }

    private func attempt(_ change: () throws -> Void) {
        do { try change(); problem = "" } catch { problem = userMessage(error) }
    }
}

struct ToolEditor: View {
    let store: ToolStore
    @Environment(\.dismiss) private var dismiss
    @ViewState private var tool: ExternalTool
    @ViewState private var arguments: String
    @ViewState private var choosingProgram = false
    @ViewState private var choosingFolder = false
    @ViewState private var problem = ""

    init(tool: ExternalTool, store: ToolStore) {
        self.store = store
        _tool = ViewState(initialValue: tool)
        _arguments = ViewState(initialValue: tool.arguments.joined(separator: "\n"))
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $tool.name)
                    LabeledContent("Program") {
                        path(tool.program, empty: "Not chosen")
                        Button("Choose…") { choosingProgram = true }
                    }
                    .fileImporter(isPresented: $choosingProgram, allowedContentTypes: [.item, .application]) {
                        if case .success(let url) = $0 { tool.program = url.path }
                    }
                    .fileDialogDefaultDirectory(URL(filePath: "/Applications"))
                }
                Section {
                    PlainTextEditor(text: $arguments, label: "Arguments").frame(height: 92)
                } header: { Text("Arguments") } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("One argument on each line, without quotes. You can use \(ToolValues.placeholders.map { "{\($0)}" }.joined(separator: " ")).")
                        Text("There is no {password}, because other programs on this Mac can read a tool's arguments.")
                    }
                    .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                }
                Section {
                    LabeledContent("Working folder") {
                        path(tool.workingFolder, empty: "Home folder")
                        if !tool.workingFolder.isEmpty { Button("Reset") { tool.workingFolder = "" } }
                        Button("Choose…") { choosingFolder = true }
                    }
                    .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) {
                        if case .success(let url) = $0 { tool.workingFolder = url.path }
                    }
                    Toggle(isOn: $tool.waitsForExit) {
                        Text("Wait until it ends")
                        Text("Before connecting: connect only once the tool ends without an error.")
                    }
                }
            }
            .formStyle(.grouped).scrollContentBackground(.hidden).frame(height: 510)
            HStack {
                Text(problem).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
            .controlSize(.large).padding([.horizontal, .bottom], 20)
        }
        .frame(width: 520).tint(.accentFill)
    }

    private func path(_ path: String, empty: String) -> some View {
        Text(path.isEmpty ? empty : path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(path)
    }

    private func save() {
        tool.arguments = arguments.split(whereSeparator: \.isNewline).map(String.init)
        do {
            try tool.executable()
            var tools = store.tools
            if let i = tools.firstIndex(where: { $0.id == tool.id }) { tools[i] = tool } else { tools.append(tool) }
            try store.save(tools)
            dismiss()
        } catch { problem = userMessage(error) }
    }
}

/// A text editor that leaves "--" and quotes alone. SwiftUI's may turn them into
/// typographic ones, which no program understands.
struct PlainTextEditor: NSViewRepresentable {
    @Binding var text: String
    let label: String

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.delegate = context.coordinator
        view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        view.textColor = .labelColor
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.setAccessibilityLabel(label)
        view.string = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.text = $text
        if let view = scroll.documentView as? NSTextView, view.string != text { view.string = text }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        func textDidChange(_ notification: Notification) {
            if let view = notification.object as? NSTextView { text.wrappedValue = view.string }
        }
    }
}
