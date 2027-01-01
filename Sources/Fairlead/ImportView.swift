import SwiftUI
import UniformTypeIdentifiers
import FairleadKit

/// Import from mRemoteNG: choose a file, unlock it, look, import.
struct ImportView: View {
    enum Step { case choose, password, review, done }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @ViewState private var step = Step.choose
    @ViewState private var file: ImportFile?
    @ViewState private var fileName = ""
    @ViewState private var plan: ImportPlan?
    @ViewState private var rows: [Row] = []
    @ViewState private var password = ""
    @ViewState private var problem = ""
    @ViewState private var refused = 0
    @ViewState private var working = false
    @ViewState private var cancelled = false
    @ViewState private var choosing = false
    @ViewState private var targeted = false

    struct Row: Identifiable {
        let id: Int, row: ImportRow
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Import from mRemoteNG").font(.title2.bold())
                Text(subtitle).foregroundStyle(.secondary)
            }
            Group {
                switch step {
                case .choose: chooser
                case .password: unlocker
                case .review: review
                case .done: summary
                }
            }
            .frame(maxWidth: .infinity, minHeight: 230, alignment: .topLeading)
            HStack {
                if working { ProgressView().controlSize(.small); Text("Decrypting…").foregroundStyle(.secondary) }
                Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                Spacer()
                if step != .done {
                    Button("Cancel", role: .cancel) { cancelled = true; file?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                }
                switch step {
                case .choose: EmptyView()
                case .password: primary("Unlock", unlock).disabled(working)
                case .review: primary("Import \(count(plan?.connectionCount() ?? 0, "connection"))", run).disabled(plan?.connectionCount() == 0 && plan?.folderCount() == 0)
                case .done: primary("Done") { dismiss() }
                }
            }
            .controlSize(.large)
        }
        .padding(22).frame(width: 720).tint(.accentTeal)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.xml, .data]) { result in
            if case .success(let url) = result { open(url) }
        }
        #if DEBUG
        .onAppear { if let url = DebugSnapshot.snapshotImport { open(url) } }
        #endif
    }

    private func primary(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(.borderedProminent).tint(.accentFill).keyboardShortcut(.defaultAction)
    }

    private var subtitle: String {
        switch step {
        case .choose: "Folders, inheritance and passwords come along."
        case .password: "\(fileName) is protected with a master password."
        case .review: "Check what will be imported from \(fileName)."
        case .done: "Import finished."
        }
    }

    // MARK: Steps

    private var chooser: some View {
        VStack(spacing: 12) {
            Image(systemName: "square.and.arrow.down").font(.system(size: 34, weight: .light)).accessibilityHidden(true)
            Text("Drop confCons.xml here").font(.headline)
            Button("Choose File…") { choosing = true }.controlSize(.large)
        }
        .frame(maxWidth: .infinity, minHeight: 230)
        .background(.primary.opacity(targeted ? 0.1 : 0.04), in: .rect(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.secondary, style: StrokeStyle(lineWidth: 1.5, dash: [6, 5])) }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, url.isFileURL else { return false }
            open(url)
            return true
        } isTargeted: { targeted = $0 }
    }

    private var unlocker: some View {
        VStack(alignment: .leading, spacing: 10) {
            SecureField("Master password", text: $password).textFieldStyle(.roundedBorder).controlSize(.large)
                .onChange(of: password) { problem = "" }
            Text("This is the password you type when mRemoteNG opens the file. Fairlead uses it once and doesn't store it.")
                .foregroundStyle(.secondary)
        }
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 10) {
            Table(rows) {
                TableColumn("Connection") { item in
                    Text("\(item.row.name) (\(item.row.protocol))").foregroundStyle(item.row.skipped ? .secondary : .primary)
                }
                TableColumn("Folder") { Text($0.row.folder.isEmpty ? "Top level" : $0.row.folder).foregroundStyle(.secondary) }
                TableColumn("Password") { item in
                    Text(item.row.skipped ? "" : passwordText(item.row.password)).foregroundStyle(.secondary)
                }.width(80)
                TableColumn("Result") { item in
                    let text = item.row.notes.joined(separator: ". ")
                    Text(item.row.skipped ? "Skipped: \(text)" : text.isEmpty ? "Ready" : text)
                        .foregroundStyle(item.row.skipped ? Color.secondary : text.isEmpty ? .good : .caution).help(text)
                }.width(min: 210)
            }
            .frame(height: 230).clipShape(.rect(cornerRadius: 10))
            if let plan {
                Text("\(count(plan.passwordCount(), "password")) will go to your Keychain. Weaker security settings in the file are never taken over.")
                if !plan.leftOut().isEmpty {
                    Label("Not imported yet: \(plan.leftOut().joined(separator: ", ")). Keep the file so you can import them once Fairlead supports them.",
                          systemImage: "info.circle").foregroundStyle(.secondary)
                }
            }
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(count(plan?.connectionCount() ?? 0, "connection")) and \(count(plan?.folderCount() ?? 0, "folder")) imported").font(.headline)
            if refused > 0 {
                Label("The Keychain refused \(count(UInt32(refused), "password")). Those connections will ask for theirs.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color.caution)
            }
            Text("Your passwords are in the Keychain. The original file still contains them too, so store it somewhere safe or delete it.")
        }
    }

    private func passwordText(_ password: RowPassword) -> String {
        switch password { case .own: "Own"; case .inherited: "Inherited"; case .none: "None" }
    }

    private func count(_ n: UInt32, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }

    // MARK: Actions

    private func open(_ url: URL) {
        fileName = url.lastPathComponent
        work {
            try ImportFile.open(path: url.path)
        } then: { opened in
            guard !cancelled else { return }
            file = opened // so that Cancel can stop the decryption
            work { opened.needsPassword() ? nil : try opened.unlock(password: "") } then: { plan in
                if let plan { show(plan) } else { step = .password }
            }
        }
    }

    private func unlock() {
        guard let file else { return }
        guard !password.isEmpty else { problem = "Enter the master password."; return }
        let attempt = password
        work { try file.unlock(password: attempt) } then: { plan in
            password = ""
            show(plan)
        }
    }

    private func show(_ plan: ImportPlan) {
        self.plan = plan
        file = nil
        rows = plan.rows().enumerated().map { Row(id: $0.offset, row: $0.element) }
        step = .review
    }

    private func run() {
        guard let plan else { return }
        do {
            refused = try model.finishImport(plan)
            step = .done
        } catch { problem = "Nothing was imported. \(userMessage(error))" }
    }

    /// Key derivation is slow on purpose, so it runs off the main thread.
    private func work<T: Sendable>(_ job: @escaping @Sendable () throws -> T, then done: @escaping @MainActor (T) -> Void) {
        problem = ""
        working = true
        Task {
            do {
                let result = try await Task.detached(operation: job).value
                working = false
                done(result)
            } catch {
                working = false
                problem = userMessage(error)
            }
        }
    }
}
