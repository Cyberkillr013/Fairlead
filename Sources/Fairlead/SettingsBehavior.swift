import SwiftUI
import FairleadKit

/// What a session is doing, whatever its protocol. The log, the tools and
/// "confirm" all go by it.
enum SessionStage: Equatable {
    case connecting, unknownKey(HostKey), changedKey(HostKey), connected, reconnecting, ended(lost: Bool)
    case unknownCertificate(ActivityEvent.Fingerprint), changedCertificate(ActivityEvent.Fingerprint)
}

struct SessionState: Equatable {
    /// Tells a new session for the same connection from the old one.
    var session: ObjectIdentifier
    var stage: SessionStage
    var trustedOnce = false
}

extension AppModel {
    /// The state of every session that exists, by item id.
    var sessionStages: [String: SessionState] {
        ssh.mapValues { session in
            let stage: SessionStage = switch session.phase {
            case .connecting: session.plan == nil ? .connecting : .reconnecting
            case .unknownKey(let key): .unknownKey(key)
            case .changedKey(_, let presented): .changedKey(presented)
            case .connected: .connected
            case .ended(let title, _): .ended(lost: title == "Disconnected")
            }
            return SessionState(session: ObjectIdentifier(session), stage: stage, trustedOnce: session.trustedOnce)
        }
        .merging(rdp.mapValues { session in
            let stage: SessionStage = switch session.phase {
            case .needsPassword, .connecting: .connecting
            case .unknownCertificate(let c): .unknownCertificate(.init(c.fingerprint))
            case .changedCertificate(_, let presented): .changedCertificate(.init(presented.fingerprint))
            case .connected: .connected
            case .reconnecting: .reconnecting
            case .ended(let title, _): .ended(lost: title == "Disconnected")
            }
            return SessionState(session: ObjectIdentifier(session), stage: stage, trustedOnce: session.trustedOnce)
        }) { a, _ in a }
        .merging(others.mapValues { SessionState(session: ObjectIdentifier($0), stage: $0.stage, trustedOnce: $0.trustedOnce) }) { a, _ in a }
    }

    // MARK: Closing

    /// Closes a session, after asking if the user wants to be asked.
    func requestClose(_ id: String) {
        let asks = switch Setting.confirmCloseTab.value {
        case .always: true
        case .connected: sessionStages[id]?.stage == .connected
        case .never: false
        }
        if asks, let item = sessionItem(id) { closing = item } else { closeSession(id) }
    }

    /// How many sessions to mention before quitting, or `nil` to just quit.
    var countToConfirmQuitting: Int? {
        let count = switch Setting.confirmQuit.value {
        case .always: layout.openTabs.count
        case .connected: connectedCount
        case .never: 0
        }
        return count > 0 ? count : nil
    }

    // MARK: Tabs and tree

    func openTab(_ id: String) { layout.open(id, nextToActive: Setting.opensTabsNextToCurrent.value) }

    func trackActiveSession() {
        guard Setting.tracksActiveSession.value, let id = layout.activeTab, library[id] != nil else { return }
        selection = id
    }

    func tabTitle(_ item: Item, showsProtocol: Bool, showsUsername: Bool) -> String {
        var title = showsProtocol ? "\(item.kind.title): \(item.name)" : item.name
        if showsUsername, let user = try? connectionSettings(item)[.username], !user.isEmpty { title += " (\(user))" }
        return title
    }

    // MARK: Signing in

    /// Whether the item or one of its folders sets this, so that the app's default doesn't apply.
    func decides(_ item: Item) -> (Field) -> Bool {
        { [library, isQuick = isQuick(item.id)] field in
            if isQuick { return item.own[field] != nil }
            // An item that is gone gets no defaults.
            return library[item.id] == nil || library.resolve(field, for: item.id).sourceId != nil
        }
    }

    /// Everything to connect with, including the default username and domain.
    func connectionSettings(_ item: Item) throws -> [Field: String] {
        signIn.filling(isQuick(item.id) ? item.own : try library.effective(for: item.id), decides: decides(item))
    }

    /// The saved password for a session that signs in as `username`: the connection's, or the default one.
    /// - Parameter encrypted: false if others could read it on the way, although the
    ///   connection's kind is encrypted. The default one is never sent then.
    func password(for item: Item, username: String, encrypted: Bool = true) throws -> String? {
        // An open tab keeps its server when the item is edited. Then the item's password
        // belongs to another server.
        if library[item.id] != nil {
            guard Self.isUnchanged(item, in: library) else { return nil }
            if let saved = try library.savedPassword(for: item.id) { return saved }
        }
        guard encrypted else { return nil }
        return try signIn.password(user: username, kind: item.kind, decides: decides(item))
    }

    // MARK: Opening again at launch

    func reopenSessions() {
        guard Setting.reopensSessions.value else { return }
        for id in UserDefaults.standard.stringArray(forKey: Setting.openSessions) ?? [] { connect(id) }
    }

    func rememberOpenSessions() {
        if Setting.reopensSessions.value {
            UserDefaults.standard.set(layout.openTabs.filter { library[$0] != nil }, forKey: Setting.openSessions)
        } else {
            UserDefaults.standard.removeObject(forKey: Setting.openSessions)
        }
    }

    // MARK: Watching sessions

    /// Logs what sessions do and runs the tools that follow them. Not `onChange`,
    /// because views may pause while the window is hidden, and not `Observations`,
    /// which skips what happens while the app is busy drawing. Goes on by itself.
    func watchSessions() {
        let now = withObservationTracking { sessionStages } onChange: { [weak self] in
            // Next in line, so it sees the finished change and nothing later.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.watchSessions() } }
        }
        let before = watched.stages
        for (id, state) in now where before[id] != state {
            if let item = sessionItem(id) { watched.places[id] = .init(item) }
            guard let place = watched.places[id] else { continue }
            var old = before[id]
            if let last = old, last.session != state.session { sessionGone(last, place); old = nil }
            sessionChanged(id, place, from: old, to: state)
        }
        for (id, last) in before where now[id] == nil {
            if let place = watched.places.removeValue(forKey: id) { sessionGone(last, place) }
        }
        watched.stages = now
    }

    private func sessionGone(_ last: SessionState, _ place: ActivityEvent.Place) {
        if last.stage == .connected { log.add(.disconnected(place, lost: false)) }
    }

    private func sessionChanged(_ id: String, _ place: ActivityEvent.Place, from old: SessionState?, to new: SessionState) {
        if case .unknownKey(let key) = old?.stage {
            switch new.stage {
            case .connecting, .connected: log.add(.hostKeyTrusted(place, key, remembered: !new.trustedOnce))
            default: break
            }
        }
        if case .unknownCertificate(let print) = old?.stage {
            switch new.stage {
            case .connecting, .connected: log.add(.certificateTrusted(place, print, remembered: !new.trustedOnce))
            default: break
            }
        }
        switch new.stage {
        case .unknownCertificate: break
        case .reconnecting: if old?.stage == .connected { log.add(.disconnected(place, lost: true)) }
        case .changedCertificate(let print): log.add(.certificateChanged(place, print))
        case .connecting:
            if case .ended = old?.stage, let item = library[id], let settings = try? library.effective(for: id), !ToolNames(settings).isEmpty {
                // Restarted from inside the tab, past the tools. Do it properly.
                reconnect(item.id)
            } else if case .unknownKey = old?.stage {} else if case .unknownCertificate = old?.stage {} else { log.add(.connecting(place)) }
        case .unknownKey: break
        case .changedKey(let key): log.add(.hostKeyChanged(place, key))
        case .connected: log.add(.connected(place))
        case .ended(let lost):
            switch old?.stage {
            case .connected: log.add(.disconnected(place, lost: lost))
            case .unknownKey: log.add(.hostKeyDeclined(place))
            case .unknownCertificate: log.add(.certificateDeclined(place))
            case .changedKey, .changedCertificate, .reconnecting: break
            default: log.add(.connectionFailed(place))
            }
            tools.finish(id)
        }
    }
}

/// Connects the settings to the running app.
struct SettingsBehavior: ViewModifier {
    let model: AppModel
    @AppStorage(Setting.reopensSessions) private var reopens
    @AppStorage(Setting.showsLogOnError) private var showsLogOnError
    @AppStorage(Setting.terminalScrollback) private var scrollback
    @AppStorage(Setting.terminalOptionIsMeta) private var optionIsMeta

    func body(content: Content) -> some View {
        content
            .task {
                guard !Self.isSnapshot else { return }
                await WebSession.removeOldRules()
                await model.updates.run()
            }
            .onAppear {
                model.watchSessions()
                if !Self.isSnapshot { model.reopenSessions() }
            }
            .onChange(of: model.layout.openTabs) { remember() }
            .onChange(of: reopens) { remember() }
            .onChange(of: model.layout.activeTab) { model.trackActiveSession() }
            .onChange(of: model.log.entries.last?.id) {
                if showsLogOnError, model.log.entries.last?.level == .error { model.showsLog = true }
            }
            .onChange(of: [scrollback, optionIsMeta ? 1 : 0]) { model.terminals.forEach { $0.applySettings() } }
            .onChange(of: Style.shared.terminal) { model.terminals.forEach { $0.applySettings() } }
            .onChange(of: NSFont.terminal) { model.terminals.forEach { $0.applySettings() } }
    }

    private func remember() { if !Self.isSnapshot { model.rememberOpenSessions() } }

    /// Snapshots use example data and must leave the preferences alone.
    private static var isSnapshot: Bool {
        #if DEBUG
        DebugSnapshot.isRequested
        #else
        false
        #endif
    }
}

struct ConfirmClosingAlert: ViewModifier {
    let model: AppModel

    func body(content: Content) -> some View {
        content.alert("Disconnect “\(model.closing?.name ?? "")”?", isPresented: Binding(
            get: { model.closing != nil }, set: { if !$0 { model.closing = nil } }), presenting: model.closing) { item in
            Button("Disconnect") { model.closeSession(item.id) }.keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("This closes the tab. You can choose when Fairlead asks in Settings, General.") }
    }
}

extension AppStorage {
    init(_ key: SettingKey<Bool>) where Value == Bool { self.init(wrappedValue: key.standard, key.name) }
    init(_ key: SettingKey<Int>) where Value == Int { self.init(wrappedValue: key.standard, key.name) }
    init(_ key: SettingKey<String>) where Value == String { self.init(wrappedValue: key.standard, key.name) }
    init(_ key: SettingKey<Value>) where Value: RawRepresentable, Value.RawValue == String { self.init(wrappedValue: key.standard, key.name) }
}
