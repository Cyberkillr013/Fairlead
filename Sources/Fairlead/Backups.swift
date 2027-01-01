import SwiftUI
import FairleadKit

/// Backup choices, kept in the app's preferences.
@MainActor
enum BackupSettings {
    static let automatic = "backupAutomatic", keep = "backupKeep", hours = "backupHours", folder = "backupFolder"
    static let defaultKeep = 20, defaultHours = 24

    private static var store: UserDefaults { .standard }

    static var policy: BackupPolicy {
        let count = store.object(forKey: keep) as? Int ?? defaultKeep
        let path = store.string(forKey: folder) ?? ""
        return BackupPolicy(automatic: store.object(forKey: automatic) as? Bool ?? true,
                            keep: UInt32(clamping: max(1, count)), folder: path.isEmpty ? nil : path)
    }

    static var interval: UInt64 {
        UInt64(clamping: max(1, store.object(forKey: hours) as? Int ?? defaultHours)) * 3600
    }
}

struct BackupSettingsView: View {
    let model: AppModel
    @AppStorage(BackupSettings.automatic) private var automatic = true
    @AppStorage(BackupSettings.keep) private var keep = BackupSettings.defaultKeep
    @AppStorage(BackupSettings.hours) private var hours = BackupSettings.defaultHours
    @AppStorage(BackupSettings.folder) private var folder = ""
    @ViewState private var choosing = false
    @ViewState private var problem = ""

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $automatic) {
                    Text("Back up automatically")
                    Text("Before changes, always before deleting, and on a schedule.")
                }
                Picker("Schedule", selection: $hours) {
                    Text("Every hour").tag(1)
                    Text("Every day").tag(24)
                    Text("Every week").tag(168)
                }
                .disabled(!automatic)
                Stepper("Keep the last \(keep) automatic backups", value: $keep, in: 1...200).disabled(!automatic)
            } footer: {
                Text("Backups list your servers and usernames but never contain a password. Passwords stay encrypted in your macOS Keychain.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Folder") {
                Text(folder.isEmpty ? "Next to your connections (default)" : folder)
                    .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                HStack {
                    Button("Choose…") { choosing = true }
                    Button("Use Default") { folder = "" }.disabled(folder.isEmpty)
                    Spacer()
                    Button("Back Up Now") {
                        do { try model.library.backUpNow(); problem = "Backed up." } catch { problem = userMessage(error) }
                    }
                }
                if !problem.isEmpty { Text(problem).font(.callout).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .onChange(of: [String(automatic), String(keep), folder]) { model.applyBackupSettings() }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { folder = url.path }
        }
    }
}

/// Lists backups and shows what restoring one would change, before doing it.
struct BackupsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @ViewState private var backups: [BackupInfo] = []
    @ViewState private var selection: String?
    @ViewState private var preview: RestorePreview?
    @ViewState private var problem = ""
    @ViewState private var deleting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Restore from Backup").font(.title2.bold())
            HStack(spacing: 14) {
                List(backups, id: \.name, selection: $selection) { backup in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Date(timeIntervalSince1970: Double(backup.createdMs) / 1000), format: .dateTime.day().month().year().hour().minute())
                            .fontWeight(.medium)
                        Text(subtitle(backup)).font(.callout).foregroundStyle(backup.connections == nil ? Color.caution : .secondary)
                    }
                    .padding(.vertical, 3)
                }
                .frame(width: 230).clipShape(.rect(cornerRadius: 10))
                .overlay { if backups.isEmpty { Text("No backups yet").foregroundStyle(.secondary) } }
                ScrollView { details.frame(maxWidth: .infinity, alignment: .leading).padding(14) }
                    .background(.primary.opacity(0.05), in: .rect(cornerRadius: 10))
            }
            .frame(height: 360)
            HStack {
                Button("Delete Backup…", role: .destructive) { deleting = true }.disabled(selection == nil)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Restore") {
                    guard let selection else { return }
                    if model.restore(selection) { dismiss() } else {
                        problem = model.notice?.text ?? ""
                        model.notice = nil
                    }
                }
                .buttonStyle(.borderedProminent).tint(.accentFill).keyboardShortcut(.defaultAction).disabled(preview.map(isSame) ?? true)
            }
            .controlSize(.large)
        }
        .padding(22).frame(width: 700).tint(.accentTeal)
        .onAppear(perform: reload)
        .onChange(of: selection) { show() }
        .confirmationDialog("Delete this backup?", isPresented: $deleting) {
            Button("Delete", role: .destructive) {
                guard let selection else { return }
                do { try model.library.deleteBackup(selection); reload() } catch { problem = userMessage(error) }
            }
        } message: { Text("Saved passwords that only this backup still needs are removed from the Keychain. You can't undo this.") }
    }

    private func subtitle(_ backup: BackupInfo) -> String {
        guard let count = backup.connections else { return "Damaged" }
        return "\(count) connection\(count == 1 ? "" : "s"), \(backup.manual ? "manual" : "automatic")"
    }

    @ViewBuilder private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !problem.isEmpty { Text(problem).foregroundStyle(.red) }
            if let preview {
                if isSame(preview) { Text("This backup is the same as what you have now.") }
                part("Comes back", preview.returning)
                part("Goes back to an older version", preview.changed)
                part("Will be removed", preview.removed)
                listing("Goes to another server", preview.newTargets.filter { $0.old != nil }.map { ($0.name + ($0.isGateway ? " (gateway)" : ""), "\($0.old ?? "") → \($0.new)") }, warning: true)
                listing("Commands, off until you check them", preview.commands.map { ("\($0.name), \($0.setting)", $0.value) }, warning: true)
                listing("Access and sign-in", preview.details.map { ("\($0.name), \($0.setting)", ($0.old.map { "\($0) → " } ?? "") + $0.new) },
                        warning: true, total: Int(preview.detailsTotal))
                if !preview.weaker.isEmpty {
                    Label("Weaker security than now: \(names(preview.weaker))", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.caution)
                }
                if !isSame(preview) {
                    Text("What you have now is backed up first, so you can undo this.").font(.callout).foregroundStyle(.secondary)
                }
            } else if problem.isEmpty {
                Text("Choose a backup to see what would change.").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func part(_ title: String, _ list: [String]) -> some View {
        if !list.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(title) (\(list.count))").fontWeight(.semibold)
                Text(names(list)).foregroundStyle(.secondary)
            }
        }
    }

    /// Values can come from a file that someone changed, so they are shown as plain text.
    @ViewBuilder private func listing(_ title: String, _ list: [(String, String)], warning: Bool, total: Int? = nil) -> some View {
        if !list.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Label("\(title) (\(total ?? list.count))", systemImage: "exclamationmark.triangle.fill").fontWeight(.semibold).foregroundStyle(Color.caution)
                ForEach(Array(list.prefix(50).enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line.0).foregroundStyle(.secondary)
                    Text(verbatim: line.1).font(.callout.monospaced()).lineLimit(4).textSelection(.enabled)
                }
                if (total ?? list.count) > 50 { Text("and \((total ?? list.count) - 50) more") }
            }
        }
    }

    private func names(_ list: [String]) -> String {
        list.prefix(12).joined(separator: ", ") + (list.count > 12 ? " and \(list.count - 12) more" : "")
    }

    private func isSame(_ p: RestorePreview) -> Bool { p.returning.isEmpty && p.removed.isEmpty && p.changed.isEmpty }

    private func reload() {
        problem = ""
        do { backups = try model.library.backups() } catch { problem = userMessage(error) }
        if !backups.contains(where: { $0.name == selection }) { selection = backups.first?.name }
        show()
    }

    private func show() {
        preview = nil
        problem = ""
        guard let selection else { return }
        do { preview = try model.library.previewRestore(selection) } catch { problem = userMessage(error) }
    }
}
