import SwiftUI
import FairleadKit

/// A tab for the kinds of connections that Fairlead makes itself: what they have in
/// common. It opens the SSH connections on the way, keeps track of the state and brings
/// a dropped session back. Subclasses speak the protocol.
@MainActor @Observable
class NetSession {
    enum Phase: Equatable {
        case connecting
        case unknownCertificate(CertificateDetails)
        case changedCertificate(approved: CertificateDetails, presented: CertificateDetails)
        case connected
        case reconnecting(RetryPlan)
        case ended(title: String, detail: String)
    }

    /// What the tab is for. It stays the same when the saved connection is edited.
    struct Place {
        let id: String, name: String, kind: ItemKind, host: String, port: UInt16
        var username: String
    }

    var place: Place
    /// The SSH connections on the way, if any.
    let guide: TunnelGuide?
    private(set) var phase = Phase.connecting
    /// The last picture of a session that dropped, blurred and only in memory.
    private(set) var lastPicture: NSImage?
    /// The server got a password in this try and hasn't let us in yet.
    var sentPassword = false
    private var socket: String?
    private var wasConnected = false
    /// The plan that brought the session back last, in case it drops again at once.
    private var lastPlan: RetryPlan?
    private var retry: Task<Void, Never>?
    private var giveUpTask: Task<Void, Never>?

    var id: String { place.id }
    var name: String { place.name }

    init(_ place: Place, guide: TunnelGuide?) {
        self.place = place; self.guide = guide
        guide?.onOpen = { [weak self] socket in
            self?.socket = socket
            self?.connect()
        }
        guide?.onFiles = { [weak self] in self?.open($0) }
        guide?.onAsk = { [weak self] in self?.giveUpTask?.cancel() } // the user decides now, however long that takes
        guide?.onEnd = { [weak self] title, detail, canRetry in
            guard let self else { return }
            socket = nil
            if canRetry, wasConnected { return lost(detail) }
            let better = canRetry ? explain(detail) : nil
            finish(better == nil ? title : "Couldn't connect", better ?? detail)
        }
    }

    // MARK: For subclasses

    /// Connects to `endpoint` and reports with `opened`, `lost` or `finish`.
    func open(_ endpoint: Endpoint) {}
    /// The same for a server's files.
    func open(_ channel: ByteChannel) {}
    /// A chance to explain better why the way to the server ended before the session worked.
    func explain(_ detail: String) -> String? { nil }
    /// Drops the connection. Nothing may be reported about it afterwards.
    func drop() {}
    /// Forgets passwords that were only kept to come back.
    func forgetSecrets() {}
    func picture() -> NSImage? { nil }
    /// Puts the keyboard into the session, unless it is in use.
    func focusIfFree() {}
    var terminal: TerminalHost? { nil }
    /// What the user should know about a session that works, instead of the usual line.
    var warning: String? { nil }
    /// The session shows a question of its own, so nothing may cover it.
    var isAsking: Bool { false }
    var trustedOnce: Bool { guide?.trustedOnce == true }

    var stage: SessionStage {
        switch phase {
        case .connecting: .connecting
        case .unknownCertificate(let c): .unknownCertificate(.init(c.fingerprint))
        case .changedCertificate(_, let presented): .changedCertificate(.init(presented.fingerprint))
        case .connected: .connected
        case .reconnecting: .reconnecting
        case .ended(let title, _): .ended(lost: title == "Disconnected")
        }
    }

    /// The session works.
    func opened() {
        if case .reconnecting(var plan) = phase {
            plan.isBack()
            lastPlan = plan
        } else { lastPlan = nil }
        endRetry()
        phase = .connected
        wasConnected = true
        sentPassword = false
        lastPicture = nil
        focusIfFree()
    }

    /// The user has to decide something first, however long that takes, or has just done so.
    func pause(_ question: Phase) {
        endRetry()
        phase = question
    }

    /// Ends the session without trying again.
    func finish(_ title: String, _ detail: String) {
        stop()
        phase = .ended(title: title, detail: detail)
    }

    /// The connection failed. A session that worked before is brought back.
    func lost(_ reason: String) {
        guard wasConnected else { return finish("Couldn't connect", guide?.unreachable ?? reason) }
        var plan: RetryPlan
        if case .reconnecting(let current) = phase {
            plan = current
            if sentPassword || guide?.sentPassword == true {
                sentPassword = false
                if plan.stopsAfterPassword() { return finish("Disconnected", RetryPlan.passwordAdvice) }
            }
        } else {
            lastPicture = picture() ?? lastPicture
            guard let new = lastPlan?.continued(reason: reason) ?? RetryPlan(reason: reason, seconds: Setting.reconnectSeconds.value), !new.isOver() else {
                return finish("Disconnected", reason)
            }
            plan = new
            giveUpTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(plan.deadline.timeIntervalSinceNow))
                if !Task.isCancelled { self?.giveUp() }
            }
        }
        closeAll()
        guard retry == nil else { return }
        guard let wait = plan.next() else { return giveUp() }
        phase = .reconnecting(plan)
        retry = Task { [weak self] in
            try? await Task.sleep(for: wait)
            if !Task.isCancelled { self?.tryAgain() }
        }
    }

    // MARK: Starting and stopping

    func start() {
        stop()
        lastPicture = nil
        lastPlan = nil
        wasConnected = false
        phase = .connecting
        begin(again: false)
    }

    private func begin(again: Bool) {
        sentPassword = false
        if let guide { guide.open(again: again) } else { connect() } // the guide comes back in onOpen
    }

    func connect() {
        // Never directly instead: that could be another machine entirely.
        guard guide == nil || socket != nil else { return finish("Couldn't connect", "The way to this server isn't open.") }
        var seconds = Setting.connectionTimeout.value
        // One slow try must not use up the whole time.
        if case .reconnecting(let plan) = phase { seconds = min(seconds, max(5, plan.remaining()), 10) }
        open(Endpoint(host: place.host, port: place.port, socket: socket, timeoutSeconds: UInt32(seconds)))
    }

    /// Now, instead of waiting for the next try.
    func tryAgain() {
        retry?.cancel()
        retry = nil
        guard case .reconnecting = phase else { return }
        closeAll()
        begin(again: true)
    }

    func giveUp() {
        let reason = if case .reconnecting(let plan) = phase { plan.reason } else { "" }
        finish("Disconnected", reason)
    }

    func stop() {
        endRetry()
        closeAll()
        forgetSecrets()
    }

    private func closeAll() {
        drop()
        socket = nil
        guide?.close()
    }

    private func endRetry() {
        retry?.cancel()
        retry = nil
        giveUpTask?.cancel()
        giveUpTask = nil
    }
}

/// The inside of these tabs: the session with the same status line and messages for all.
struct NetSessionView: View {
    let session: NetSession
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var windowScheme

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch session {
                case let telnet as TelnetSession: TelnetView(session: telnet)
                case let web as WebSession: WebSessionView(session: web)
                case let files as SFTPSession: SFTPSessionView(session: files)
                case let screen as VNCSession: VNCSessionView(session: screen)
                default: Color.clear
                }
            }
            .id(ObjectIdentifier(session))
            .overlay { overlay }
            statusBar
        }
        .background(Color(red: 0.05, green: 0.08, blue: 0.10))
    }

    @ViewBuilder private var overlay: some View {
        if let guide = session.guide, let question = guide.question {
            Dimmed { EmptyView() }.overlay { PasswordPrompt(session: guide, question: question).id(question.id).environment(\.colorScheme, windowScheme) }
        } else {
            switch session.phase {
            case .connecting where session.isAsking: EmptyView()
            case .connecting, .unknownCertificate: Dimmed { ProgressView("Connecting to \(session.place.host)…").controlSize(.large) }
            case .connected, .changedCertificate: EmptyView()
            case .reconnecting(let plan):
                LostConnection(picture: session.lastPicture, title: "Disconnected", reason: plan.reason, plan: plan,
                               onReconnect: { session.tryAgain() }, onStop: { session.giveUp() })
            case .ended(let title, let detail):
                // A session that ended properly keeps its last text readable.
                if title != "Session ended" {
                    LostConnection(picture: session.lastPicture, title: title, reason: detail,
                                   onReconnect: { model.reconnect(session.id) }, onStop: { model.closeSession(session.id) })
                }
            }
        }
    }

    private var statusBar: some View {
        HStack(spacing: 7) {
            Image(systemName: status.symbol)
            Text(status.text).lineLimit(1).truncationMode(.tail)
            Spacer()
            if session.phase == .connected, let screen = session as? VNCSession {
                if screen.viewOnly { Text("View only") } else if session.place.kind == .vnc { Button("Ctrl+Alt+Del") { screen.view.type([Keysym.control, Keysym.alt, Keysym.delete]) } }
            }
            if case .ended = session.phase {
                Button("Reconnect") { model.reconnect(session.id) }
                Button("Close") { model.closeSession(session.id) }
            }
        }
        .font(.app(.caption)).foregroundStyle(status.color).controlSize(.small)
        .padding(.horizontal, 16).frame(height: 30)
        .background(Color(red: 0.05, green: 0.08, blue: 0.10)).environment(\.colorScheme, .dark)
    }

    private var status: (symbol: String, text: String, color: Color) {
        let calm = Color(white: 0.75), good = Color(red: 0.56, green: 0.86, blue: 0.69), warn = Color(red: 1, green: 0.82, blue: 0.54)
        return switch session.phase {
        case .connecting: ("ellipsis.circle", "Connecting", calm)
        case .unknownCertificate: ("questionmark.circle", "Waiting for you to check the certificate", warn)
        case .changedCertificate: ("xmark.shield.fill", "Blocked: the certificate has changed", warn)
        case .connected where session.warning != nil: ("exclamationmark.triangle.fill", session.warning ?? "", warn)
        case .reconnecting: ("arrow.clockwise", "Disconnected, trying again", warn)
        case .ended(let title, let detail): ("bolt.slash", detail.isEmpty ? title : "\(title). \(detail)", calm)
        case .connected where !session.place.kind.isEncrypted:
            if let guide = session.guide {
                ("lock.open.fill", "Connected. Encrypted as far as \(guide.server.name), not from there on", warn)
            } else {
                ("lock.open.fill", "Connected, not encrypted: others on the network can read this", warn)
            }
        case .connected where session.trustedOnce: ("lock.open", "Connected, server trusted for this session only", warn)
        case .connected: ("lock.fill", "Connected, encrypted, server trusted", good)
        }
    }
}

/// Covers a session while there is something to wait for.
struct Dimmed<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 12) { content }.foregroundStyle(.white).environment(\.colorScheme, .dark)
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(.black.opacity(0.72))
    }
}
