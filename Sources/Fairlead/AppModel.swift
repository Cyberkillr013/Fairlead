import SwiftUI
import FairleadKit

/// Opens the connection file at launch, or explains why it can't.
@MainActor @Observable
final class Launch {
    private(set) var model: AppModel?
    private(set) var problem = ""
    private(set) var canSetAside = false

    private static var file: String {
        #if DEBUG
        if DebugSnapshot.isRequested { return DebugSnapshot.file }
        #endif
        return URL.applicationSupportDirectory.appending(path: "Fairlead/connections.json").path
    }

    private static var vault: any PasswordVault {
        #if DEBUG
        if DebugSnapshot.isRequested { return DebugSnapshot.NoVault() }
        #endif
        return KeychainVault()
    }

    init() { open() }

    func open() {
        do {
            let library = try Library(path: Self.file, vault: Self.vault)
            try? library.removeUnusedPasswords()
            let keys = URL(filePath: Self.file).deletingLastPathComponent().appending(path: "ssh-host-keys.json").path
            model = AppModel(library: library, hostKeys: Result { try HostKeyStore.open(path: keys) },
                             folder: URL(filePath: Self.file).deletingLastPathComponent(), signIn: DefaultSignIn(vault: Self.vault))
        } catch {
            problem = userMessage(error)
            if case CoreError.Damaged = error { canSetAside = true } else { canSetAside = false }
        }
    }

    func setAsideAndStartEmpty() {
        do {
            let moved = try setAside(path: Self.file)
            open()
            if (try? model?.library.backups().isEmpty) == false {
                model?.showsBackups = true
            } else {
                model?.notice = Notice(title: "The damaged file was kept", text: "It is now named \(URL(filePath: moved).lastPathComponent), in the same folder.")
            }
        } catch { problem = userMessage(error) }
    }
}

struct ConnectionProblem: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct Notice: Identifiable {
    let id = UUID()
    var title: String, text: String
}

@MainActor @Observable
final class AppModel {
    enum FocusRequest { case search, quickConnect }

    let library: Library
    var layout = SessionLayout()
    var selection: String?
    var query = ""
    var favoritesOnly = false
    var sidebarVisible = true
    var focusRequest: FocusRequest?
    var editing: Item?
    var deleting: Item?
    var notice: Notice?
    var showsBackups = false
    var showsImport = false
    /// The item whose host key the user wants to forget.
    var forgetting: Item?
    /// The session the user wants to close, while asking whether to.
    var closing: Item?
    var showsLog = false
    let log: ActivityLog
    let tools: ToolRunner
    let signIn: DefaultSignIn
    private(set) var ssh: [String: SSHSession] = [:]
    /// Goes up when a host key is trusted or forgotten, to refresh the properties panel.
    private var hostKeyChanges = 0
    /// If the approved keys can't be read, no SSH connection is made at all.
    private let hostKeys: Result<HostKeyStore, any Error>
    private var quick: [String: Item] = [:]

    init(library: Library, hostKeys: Result<HostKeyStore, any Error>, folder: URL, signIn: DefaultSignIn) {
        self.library = library
        self.hostKeys = hostKeys
        self.signIn = signIn
        log = ActivityLog(file: LogFile(path: folder.appending(path: "activity.log").path))
        tools = ToolRunner(store: ToolStore(path: folder.appending(path: "external-tools.json").path), log: log)
        applyBackupSettings()
        selection = library.items.first?.id
    }

    var visibleIDs: Set<String> { library.visibleIDs(query: query, favoritesOnly: favoritesOnly) }
    var isFiltering: Bool { favoritesOnly || !query.allSatisfy(\.isWhitespace) }
    var selectedItem: Item? { selection.flatMap { library[$0] } }
    var canConnectSelection: Bool { selectedItem.map { !$0.isFolder } ?? false }

    /// A saved connection, or a one-off from Quick connect.
    func sessionItem(_ id: String) -> Item? { library[id] ?? quick[id] }
    func isQuick(_ id: String) -> Bool { quick[id] != nil }

    func markReviewed(_ ids: [String]) {
        attempt("Couldn't turn these on") { for id in Set(ids) { try library.markReviewed(id) } }
    }

    func wake(_ item: Item) {
        if attempt("Couldn't wake \(item.name)", { try WakeOnLAN.send(to: item.macAddress) }) { log.add(.woken(.init(item))) }
    }

    /// Runs a change and shows a message if it is refused. Returns whether it worked.
    @discardableResult
    func attempt(_ title: String, _ change: () throws -> Void) -> Bool {
        do { try change(); return true } catch {
            notice = Notice(title: title, text: userMessage(error))
            log.add(.changeRefused)
            return false
        }
    }

    func connect(_ id: String) {
        guard let item = library[id], !item.isFolder else { return }
        start(item)
    }

    private func start(_ item: Item) {
        guard toolsReady(for: item) else { return } // comes back here once they are done
        if item.kind == .ssh, ssh[item.id] == nil {
            do {
                let session = try makeSession(item)
                ssh[item.id] = session
                session.start()
            } catch {
                notice = Notice(title: "No SSH connection was made", text: userMessage(error))
                log.add(.connectionFailed(.init(item)))
                return
            }
        }
        openTab(item.id)
    }

    private func makeSession(_ item: Item) throws -> SSHSession {
        let id = item.id, isSaved = library[id] != nil
        // `effective` leaves out imported settings that nobody has reviewed yet.
        let settings = signIn.filling(isSaved ? try library.effective(for: id) : item.own, decides: decides(item))
        if let tunnel = settings[.tunnel], !tunnel.isEmpty {
            // Never connect directly instead: that could be another machine entirely.
            throw ConnectionProblem(message: tunnel == Field.missingTunnel
                ? "\(item.name) should connect through another connection, which was deleted. Choose a new one under Edit, Session."
                : "\(item.name) is set to connect through another connection. Fairlead can't do that yet.")
        }
        return SSHSession(
            id: id, name: item.name, target: SSHTarget(host: item.host, port: item.port, user: settings[.username] ?? ""), keys: try hostKeys.get(),
            options: addingTimeout(Setting.connectionTimeout.value, to: try sshOptionArguments(text: settings[.sshOptions] ?? "")), openingCommand: settings[.openingCommand] ?? "",
            savedPassword: { [weak self] in try self?.password(for: item, username: settings[.username] ?? "") },
            savePassword: isSaved ? { [library] password in
                if let item = library[id] { try library.save(item, password: .set(password)) }
            } : nil)
    }

    /// The first session that needs a decision about a host key.
    var hostKeyRequest: SSHSession? {
        layout.openTabs.compactMap { ssh[$0] }.first {
            switch $0.phase { case .unknownKey, .changedKey: true; default: false }
        }
    }

    func trustedKey(of item: Item) -> HostKey? {
        _ = (hostKeyChanges, ssh[item.id]?.phase)
        guard item.kind == .ssh else { return nil }
        return (try? hostKeys.get())?.lookup(host: item.host, port: item.port)
    }

    func forgetKey(of item: Item) throws {
        try hostKeys.get().forget(host: item.host, port: item.port)
        hostKeyChanges += 1
        log.add(.hostKeyForgotten(.init(item)))
    }

    func reveal(_ id: String) { selection = id; sidebarVisible = true }

    func closeSession(_ id: String) {
        ssh.removeValue(forKey: id)?.stop()
        tools.cancel(id)
        tools.finish(id)
        quick[id] = nil
        layout.close(id)
    }

    /// Starts over: with the item's current settings, and a new look at the host key.
    func reconnectActive() { if let id = layout.activeTab { reconnect(id) } }

    func reconnect(_ id: String) {
        guard let item = sessionItem(id), item.kind == .ssh else { return }
        ssh.removeValue(forKey: id)?.stop()
        start(item)
    }

    var canReconnect: Bool { layout.activeTab.flatMap { ssh[$0] } != nil }
    var connectedCount: Int { sessionStages.values.count { $0.stage == .connected } }
    func stopAll() { ssh.values.forEach { $0.stop() }; tools.finishAll() }

    func quickConnect(_ text: String, kind: ItemKind) -> Bool {
        guard let target = parseQuickConnect(text: text) else { return false }
        let id = "quick-\(UUID())"
        var item = Item(new: kind, name: target.host, host: target.host, own: target.user.map { [.username: $0] } ?? [:])
        item.id = id
        quick[id] = item
        start(item)
        return true
    }

    func add(_ kind: ItemKind) {
        let folder = selectedItem.flatMap { $0.isFolder ? $0.id : $0.parent }
        editing = Item(new: kind, parent: folder)
    }

    func duplicate(_ id: String) {
        attempt("Couldn't duplicate") { selection = try library.duplicate(id) }
    }

    func toggleFavorite(_ id: String) {
        attempt("Couldn't change the favorite") { try library.toggleFavorite(id) }
    }

    func confirmDelete() {
        guard let item = deleting else { return }
        deleting = nil
        attempt("Couldn't finish deleting") { try library.delete(item.id) }
        treeChanged(fallback: item.parent)
    }

    #if DEBUG
    func trustForSnapshot(_ item: Item, _ key: HostKey) throws { try hostKeys.get().trust(host: item.host, port: item.port, key: key) }
    func confirmDeleteForSnapshot(_ id: String) { deleting = library[id]; confirmDelete() }
    #endif

    private func treeChanged(fallback: String? = nil) {
        for id in layout.openTabs where sessionItem(id) == nil { closeSession(id) }
        if selectedItem == nil { selection = fallback.flatMap { library[$0]?.id } ?? library.items.first?.id }
        reportBackupProblem()
    }

    /// Returns how many passwords the Keychain refused.
    func finishImport(_ plan: ImportPlan) throws -> Int {
        defer { reportBackupProblem() }
        let before = library.items.count
        let refused = try library.importPlan(plan)
        if selection == nil { selection = library.items.first?.id }
        log.add(.imported(connections: library.items.count - before, passwordsRefused: refused))
        return refused
    }

    // MARK: Backups

    @discardableResult
    func applyBackupSettings() -> Bool {
        attempt("Couldn't use these backup settings") { try library.setBackupPolicy(BackupSettings.policy) }
    }

    func backUpNow() {
        if attempt("Couldn't back up", { try library.backUpNow() }) {
            notice = Notice(title: "Backed up", text: "This backup is kept until you delete it.")
            log.add(.backedUp)
        }
    }

    func restore(_ name: String) -> Bool {
        defer { treeChanged() }
        let worked = attempt("Nothing was restored") { try library.restore(name) }
        log.add(worked ? .restored : .restoreFailed)
        return worked
    }

    /// Checks every few minutes, so a Mac that sleeps a lot still gets its backups.
    func runBackupSchedule() async {
        while !Task.isCancelled {
            if BackupSettings.policy.automatic {
                do { try await library.backUpIfDue(every: BackupSettings.interval) } catch { reportBackupProblem(userMessage(error)) }
            }
            try? await Task.sleep(for: .seconds(300))
        }
    }

    private var reportedBackupProblem = false

    /// Says once per launch that backups are failing, not on every edit.
    private func reportBackupProblem(_ text: String? = nil) {
        guard let text = text ?? library.takeBackupProblem() else { return }
        log.add(.backupFailed)
        guard !reportedBackupProblem else { return }
        reportedBackupProblem = true
        notice = Notice(title: "Automatic backup failed", text: "\(text) Your changes are saved. Check the backup folder in Settings.")
    }

    func count(inside item: Item) -> Int { library.items.count { $0.id != item.id && library.isInside($0.id, item.id) } }

    func closeActive() { if let id = layout.activeTab { requestClose(id) } }
    func toggleSplit() { withAnimation(.snappy) { layout.toggleSplit() } }
    func toggleSidebar() { withAnimation(.snappy) { sidebarVisible.toggle() } }

    /// Fake hosts from the ranges reserved for documentation (RFC 2606 and RFC 5737).
    func addExamples() {
        attempt("Couldn't add the examples") {
            let prod = try library.save(Item(new: .folder, name: "Production", own: [.username: "ops-admin", .domain: "CORP"]))
            let win = try library.save(Item(new: .folder, name: "Windows servers", parent: prod))
            let first = try library.save(Item(new: .rdp, name: "dc01", host: "dc01.corp.example", parent: win, favorite: true))
            try library.save(Item(new: .rdp, name: "fs02", host: "fs02.corp.example", parent: win))
            try library.save(Item(new: .rdp, name: "app03", host: "192.0.2.33", parent: win, own: [.username: "app-deploy"]))
            let lin = try library.save(Item(new: .folder, name: "Linux servers", parent: prod, own: [.username: "deploy"]))
            try library.save(Item(new: .ssh, name: "web-01", host: "web-01.corp.example", parent: lin, favorite: true))
            try library.save(Item(new: .ssh, name: "db-01", host: "192.0.2.61", parent: lin, own: [.username: "postgres"]))
            let lab = try library.save(Item(new: .folder, name: "Lab", own: [.username: "lab"]))
            try library.save(Item(new: .rdp, name: "legacy-hmi", host: "198.51.100.20", parent: lab, nlaRequired: false))
            selection = first
        }
    }
}
