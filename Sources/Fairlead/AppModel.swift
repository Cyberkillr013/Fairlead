import SwiftUI
import FairleadKit

/// Opens the connection file at launch, or explains why it can't.
@MainActor @Observable
final class Launch {
    private(set) var model: AppModel?
    private(set) var problem = ""
    private(set) var canSetAside = false

    static var folder: URL { URL(filePath: file).deletingLastPathComponent() }

    private static var file: String {
        #if DEBUG
        if DebugSnapshot.isRequested { return DebugSnapshot.file }
        #endif
        return URL.applicationSupportDirectory.appending(path: "Fairlead/connections.json").path
    }

    private static var vault: any PasswordVault {
        #if DEBUG
        if DebugSnapshot.isRequested { return DebugSnapshot.vault }
        #endif
        return KeychainVault()
    }

    init() { open() }

    func open() {
        do {
            let library = try Library(path: Self.file, vault: Self.vault)
            let keys = URL(filePath: Self.file).deletingLastPathComponent().appending(path: "ssh-host-keys.json").path
            model = AppModel(library: library, hostKeys: Result { try HostKeyStore.open(path: keys) },
                             certificates: Result { try CertificateStore.open(path: keys.replacing("ssh-host-keys.json", with: "rdp-certificates.json")) },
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
    var showsStudio = false
    let log: ActivityLog
    let tools: ToolRunner
    let signIn: DefaultSignIn
    let updates = Updates.ofThisApp()
    private(set) var ssh: [String: SSHSession] = [:]
    private(set) var rdp: [String: RDPSession] = [:]
    /// All the other kinds.
    private(set) var others: [String: NetSession] = [:]
    /// Goes up when a key or certificate is trusted or forgotten, to refresh the properties panel.
    private var trustChanges = 0
    /// If the approved keys can't be read, no SSH connection is made at all.
    private let hostKeys: Result<HostKeyStore, any Error>
    /// The same for certificates and remote desktops.
    private let certificates: Result<CertificateStore, any Error>
    private var quick: [String: Item] = [:]
    /// What `watchSessions` saw last.
    @ObservationIgnored var watched: (stages: [String: SessionState], places: [String: ActivityEvent.Place]) = ([:], [:])

    init(library: Library, hostKeys: Result<HostKeyStore, any Error>, certificates: Result<CertificateStore, any Error>,
         folder: URL, signIn: DefaultSignIn) {
        self.library = library
        self.hostKeys = hostKeys
        self.certificates = certificates
        self.signIn = signIn
        log = ActivityLog(file: LogFile(path: folder.appending(path: "activity.log").path))
        tools = ToolRunner(store: ToolStore(path: folder.appending(path: "external-tools.json").path), log: log)
        // Only with the right backup folder in place, or passwords that backups still need would go.
        if applyBackupSettings() { try? library.removeUnusedPasswords() }
        selection = library.items.first?.id
    }

    var visibleIDs: Set<String> { library.visibleIDs(query: query, favoritesOnly: favoritesOnly) }
    var isFiltering: Bool { favoritesOnly || !query.allSatisfy(\.isWhitespace) }
    var selectedItem: Item? { selection.flatMap { library[$0] } }
    var canConnectSelection: Bool { selectedItem.map { !$0.isFolder } ?? false }

    /// A saved connection, or a one-off from Quick connect.
    func sessionItem(_ id: String) -> Item? { library[id] ?? quick[id] }
    func isQuick(_ id: String) -> Bool { quick[id] != nil }

    func markReviewed(_ id: String, shown: [PendingSetting]) {
        attempt("Couldn't turn these on") { try library.markReviewed(id, shown: shown) }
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
        do {
            if item.kind == .ssh, ssh[item.id] == nil {
                let session = try makeSession(item)
                ssh[item.id] = session
                session.start()
            } else if item.kind == .rdp, rdp[item.id] == nil {
                let session = try makeRDPSession(item)
                rdp[item.id] = session
                openTab(item.id) // first, so the desktop gets the size of the tab
                session.start()
            } else if ![.ssh, .rdp].contains(item.kind), others[item.id] == nil {
                let session = try makeNetSession(item)
                others[item.id] = session
                openTab(item.id)
                session.start()
            }
        } catch {
            notice = Notice(title: "No connection was made", text: userMessage(error))
            log.add(.connectionFailed(.init(item)))
            return
        }
        openTab(item.id)
    }

    private func makeRDPSession(_ item: Item) throws -> RDPSession {
        let id = item.id
        let settings = try connectionSettings(item)
        let route = try library.route(through: settings[.tunnel], for: item.name)
        guard ["", "never"].contains(settings[.gatewayUsage] ?? "") else {
            // Never connect directly instead: that could be another machine entirely.
            throw ConnectionProblem(message: "\(item.name) is set to use a gateway. Fairlead can't do that yet.")
        }
        // A stricter setting that can't be kept must stop the connection, not be ignored.
        let protection = settings[.credentialProtection] ?? "off"
        guard protection != "remote_guard" else {
            throw ConnectionProblem(message: "\(item.name) asks for Remote Credential Guard, which only works on Windows. Restricted Admin is possible.")
        }
        guard protection == "off" || item.nlaRequired else {
            throw ConnectionProblem(message: "\(item.name) asks for Restricted Admin, which needs Network Level Authentication. Turn that on under Edit, Security.")
        }
        var options = RDPOptions(host: item.host, port: item.port)
        options.username = settings[.username] ?? ""
        options.domain = settings[.domain] ?? ""
        options.timeoutSeconds = UInt32(clamping: Setting.connectionTimeout.value)
        options.allowWithoutNLA = !item.nlaRequired
        options.allowTLS10 = item.minTls == .tls10
        options.requiresTLS13 = item.minTls == .tls13
        options.restrictedAdmin = protection == "restricted_admin"
        func isOn(_ field: Field) -> Bool { settings[field] == "on" }
        options.playsSound = settings[.sound] == "local"
        options.playsSoundOnServer = settings[.sound] == "remote"
        options.soundQuality = ["high": 0, "medium": 1][settings[.soundQuality] ?? ""] ?? 2
        options.sharesMicrophone = isOn(.microphone)
        options.sharesClipboard = isOn(.clipboard)
        options.colorDepth = UInt32(settings[.colorDepth] ?? "") ?? 32
        options.networkType = ["modem": 1, "broadband_low": 2, "satellite": 3, "broadband_high": 4, "wan": 5][settings[.networkType] ?? ""] ?? 6
        options.showsWallpaper = isOn(.wallpaper)
        options.showsThemes = isOn(.themes)
        options.smoothsFonts = isOn(.fontSmoothing)
        options.composesDesktop = isOn(.desktopComposition)
        options.dragsWindows = isOn(.windowDrag)
        options.animatesMenus = isOn(.menuAnimations)
        options.cachesBitmaps = isOn(.bitmapCache)
        options.isAdminSession = isOn(.console)
        options.loadBalanceInfo = settings[.loadBalanceInfo] ?? ""
        options.startProgram = settings[.startProgram] ?? ""
        options.startFolder = settings[.startFolder] ?? ""
        options.sharesPrinters = settings[.printers] == "on"
        options.sharesSmartCards = settings[.smartCards] == "on"
        let session = RDPSession(
            id: id, name: item.name, options: options, certificates: certificates, reconnectSeconds: Setting.reconnectSeconds.value,
            guide: route.isEmpty ? nil : TunnelGuide(SSHTunnel(through: route, to: item.host, port: item.port, keys: try hostKeys.get(), helper: SSHSession.helper), to: item.name),
            resolution: settings[.resolution] ?? "fit", idleMinutes: Int(settings[.idleTimeout] ?? "") ?? 0,
            savedPassword: { [weak self] in try self?.password(for: item, username: settings[.username] ?? "") },
            savePassword: passwordSaver(for: item, username: settings[.username] ?? ""))
        session.onTrust = { [weak self] in self?.trustChanges += 1 }
        session.screen.view.sendsKeyCombinations = settings[.keyCombinations] == "on"
        return session
    }

    private func makeNetSession(_ item: Item) throws -> NetSession {
        let settings = try connectionSettings(item)
        let route = try library.route(through: settings[.tunnel], for: item.name)
        if item.kind == .sftp { return try makeFileSession(item, settings, route) }
        let guide = route.isEmpty ? nil : TunnelGuide(SSHTunnel(through: route, to: item.host, port: item.port, keys: try hostKeys.get(), helper: SSHSession.helper), to: item.name)
        let username = settings[.username] ?? ""
        let place = NetSession.Place(id: item.id, name: item.name, kind: item.kind, host: item.host, port: item.port, username: username)
        let savedPassword = { [weak self] in try self?.password(for: item, username: username) }
        switch item.kind {
        case .telnet: return TelnetSession(place, guide: guide, savedPassword: savedPassword)
        case .https, .http:
            let session = WebSession(place, page: settings[.webPath] ?? "", guide: guide, certificates: certificates,
                                     savedPassword: { [weak self] in try self?.password(for: item, username: username, encrypted: $0) }, savePassword: passwordSaver(for: item, username: username))
            session.onTrust = { [weak self] in self?.trustChanges += 1 }
            return session
        case .vnc, .ard:
            return VNCSession(place, guide: guide, isActualSize: settings[.screenSize] == "actual", viewOnly: settings[.viewOnly] == "on", sharesClipboard: settings[.screenClipboard] == "on",
                              savedPassword: savedPassword, savePassword: passwordSaver(for: item, username: username))
        case .folder, .rdp, .ssh, .sftp: throw ConnectionProblem(message: "\(item.name) can't be opened like this.")
        }
    }

    /// The server itself is the last of the SSH connections here.
    private func makeFileSession(_ item: Item, _ settings: [Field: String], _ route: [SSHHop]) throws -> NetSession {
        let username = settings[.username] ?? "", save = passwordSaver(for: item, username: username)
        let options = addingTimeout(Setting.connectionTimeout.value, to: try sshOptionArguments(text: settings[.sshOptions] ?? ""))
        let server = SSHHop(id: item.id, name: item.name, target: SSHTarget(host: item.host, port: item.port, user: username), options: options,
                            savedPassword: { [weak self] in try self?.password(for: item, username: username) },
                            savePassword: save.map { save in { password in try save(username, password) } })
        let guide = TunnelGuide(SSHTunnel(toFilesOf: route + [server], keys: try hostKeys.get(), helper: SSHSession.helper), to: item.name)
        return SFTPSession(.init(id: item.id, name: item.name, kind: item.kind, host: item.host, port: item.port, username: username),
                           folder: settings[.remoteFolder] ?? "", guide: guide) { [log] in log.add($0(.init(item))) }
    }

    /// Saves a password that worked, or `nil` for a quick connection.
    private func passwordSaver(for item: Item, username old: String) -> ((_ username: String, _ password: String) throws -> Void)? {
        guard library[item.id] != nil else { return nil }
        return { [library] username, password in
            guard var now = library[item.id], Self.isUnchanged(item, in: library) else { return }
            // The password belongs to the name it was typed with, or the next sign-in would use the wrong pair.
            if username != old { now.own[.username] = username }
            try library.save(now, password: .set(password))
        }
    }

    /// Every terminal in a tab, for the app's settings.
    var terminals: [TerminalHost] { ssh.values.map(\.terminal) + others.values.compactMap(\.terminal) }

    /// The first session that needs a decision about its certificate.
    var certificateRequest: CertificateRequest? {
        let askers = layout.openTabs.compactMap { id -> CertificateRequest? in
            let asker: (any CertificateAsker)? = if let session = rdp[id] { session } else { others[id] as? any CertificateAsker }
            return asker.map { CertificateRequest(id: id, asker: $0) }
        }
        return askers.first { $0.asker.certificateState != nil }
    }

    private func makeSession(_ item: Item) throws -> SSHSession {
        let id = item.id, isSaved = library[id] != nil
        // This leaves out imported settings that nobody has reviewed yet.
        let settings = try connectionSettings(item)
        let route = try library.route(through: settings[.tunnel], for: item.name)
        let tunnel = route.isEmpty ? nil : SSHTunnel(through: route, to: item.host, port: item.port, keys: try hostKeys.get(), helper: SSHSession.helper)
        let options = addingTimeout(Setting.connectionTimeout.value, to: try sshOptionArguments(text: settings[.sshOptions] ?? ""))
        return SSHSession(
            id: id, name: item.name, target: SSHTarget(host: item.host, port: item.port, user: settings[.username] ?? ""), keys: try hostKeys.get(),
            options: options, openingCommand: settings[.openingCommand] ?? "", tunnel: tunnel, reconnectSeconds: Setting.reconnectSeconds.value,
            savedPassword: { [weak self] in try self?.password(for: item, username: settings[.username] ?? "") },
            savePassword: isSaved ? { [library] password in
                if let now = library[id], Self.isUnchanged(item, in: library) { try library.save(now, password: .set(password)) }
            } : nil)
    }

    /// The first session that needs a decision about a host key.
    var hostKeyRequest: HostKeyRequest? {
        let askers = layout.openTabs.compactMap { id -> HostKeyRequest? in
            let asker: (any HostKeyAsker)? = if let session = ssh[id] { session } else { rdp[id]?.guide ?? others[id]?.guide }
            return asker.map { HostKeyRequest(id: id, asker: $0) }
        }
        return askers.first { $0.asker.keyState != nil }
    }

    /// What identifies this server, if the user approved it: a host key or a certificate.
    func trustedIdentity(of item: Item) -> (title: String, fingerprint: String)? {
        _ = (trustChanges, ssh[item.id]?.phase, others[item.id]?.phase)
        switch item.kind {
        case .folder, .telnet, .http, .vnc, .ard: return nil
        case .ssh, .sftp: return (try? hostKeys.get())?.lookup(host: item.host, port: item.port).map { ("Trusted host key", $0.fingerprint) }
        case .rdp, .https:
            guard let approved = try? certificates.get().lookup(host: item.host, port: item.port) else { return nil }
            return ("Trusted certificate", certificateFingerprint(sha256: approved.sha256).replacing("\n", with: " "))
        }
    }

    func forgetIdentity(of item: Item) throws {
        if item.kind.usesCertificate { try certificates.get().forget(host: item.host, port: item.port) }
        else { try hostKeys.get().forget(host: item.host, port: item.port) }
        trustChanges += 1
        log.add(item.kind.usesCertificate ? .certificateForgotten(.init(item)) : .hostKeyForgotten(.init(item)))
    }

    func reveal(_ id: String) { selection = id; sidebarVisible = true }

    private func endSession(_ id: String) {
        ssh.removeValue(forKey: id)?.stop()
        rdp.removeValue(forKey: id)?.stop()
        others.removeValue(forKey: id)?.stop()
    }

    func closeSession(_ id: String) {
        endSession(id)
        tools.cancel(id)
        tools.finish(id)
        quick[id] = nil
        layout.close(id)
    }

    /// An open tab keeps its server when the item is edited. The item's password then
    /// belongs to another server, and the tab's password doesn't belong to the item.
    static func isUnchanged(_ item: Item, in library: Library) -> Bool {
        guard let now = library[item.id] else { return false }
        return now.host == item.host && now.port == item.port && now.kind == item.kind
    }

    func reconnectActive() { if let id = layout.activeTab { reconnect(id) } }

    /// Starts over: with the item's current settings, and a new look at its identity.
    func reconnect(_ id: String) {
        guard let item = sessionItem(id) else { return }
        endSession(id)
        start(item)
    }

    var canReconnect: Bool { layout.activeTab != nil }
    var connectedIDs: Set<String> { Set(sessionStages.filter { $0.value.stage == .connected }.keys) }
    var connectedCount: Int { connectedIDs.count }
    func stopAll() { ssh.values.forEach { $0.stop() }; rdp.values.forEach { $0.stop() }; others.values.forEach { $0.stop() }; tools.finishAll() }

    func quickConnect(_ text: String, kind: ItemKind) -> Bool {
        let id = "quick-\(UUID())"
        var item: Item
        if kind.isWeb {
            guard parseWebAddress(text: text) != nil else { return false }
            item = Item(new: kind, host: text).completed()
        } else {
            guard let target = parseQuickConnect(text: text) else { return false }
            item = Item(new: kind, name: target.host, host: target.host, own: target.user.map { [.username: $0] } ?? [:])
        }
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
