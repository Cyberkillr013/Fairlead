import SwiftUI
import AppKit
import SwiftTerm
import FairleadKit

/// One SSH tab: checks the host key, runs ssh in a terminal and answers its questions.
@MainActor @Observable
final class SSHSession: Identifiable {
    enum Phase: Equatable {
        /// Looking at the host key, or signing in.
        case connecting
        case unknownKey(HostKey)
        case changedKey(trusted: HostKey, presented: HostKey)
        case connected
        case ended(title: String, detail: String)
    }

    struct Question {
        let id = UUID()
        let question: SSHQuestion
        let canSave: Bool
        /// The answer, or `nil` to refuse, and whether to save it. Belongs to the
        /// server that asked, so the answer can't end up at another one.
        fileprivate let answer: (String?, Bool) -> Void
    }

    /// A server that a question or a host key is about.
    struct Server {
        let id: String, name: String, target: SSHTarget
        /// The connection it is on the way to, unless it is the one the tab is for.
        var onTheWayTo: String?
    }

    let id: String, name: String
    let target: SSHTarget
    let terminal = TerminalHost()
    private(set) var phase = Phase.connecting
    private(set) var question: Question?
    /// The key this connection is pinned to, once approved.
    private(set) var key: HostKey?
    private(set) var trustedOnce = false
    /// Whom `phase` and `question` are about: this connection's server or one on the way.
    private(set) var server: Server

    private let keys: HostKeyStore
    private let options: [String], openingCommand: String
    private let savedPassword: () throws -> String?
    private let savePassword: ((String) throws -> Void)?
    private let tunnel: SSHTunnel?
    /// Where the tunnel starts. Always set when there is a tunnel to go through.
    private var entrance: String?
    private var askpass: Askpass?
    private var folder: PrivateFolder?
    private var usedSavedPassword = false
    private var passwordToSave: String?
    private var wasConnected = false
    /// Goes up with every start, so late answers from an earlier try are ignored.
    private var attempt = 0

    init(id: String, name: String, target: SSHTarget, keys: HostKeyStore, options: [String] = [], openingCommand: String = "", tunnel: SSHTunnel? = nil,
         savedPassword: @escaping () throws -> String?, savePassword: ((String) throws -> Void)?) {
        self.id = id; self.name = name; self.target = target; self.keys = keys
        self.options = options; self.openingCommand = openingCommand; self.tunnel = tunnel
        server = Server(id: id, name: name, target: target)
        self.savedPassword = savedPassword; self.savePassword = savePassword
        terminal.onExit = { [weak self] code in self?.processEnded(code) }
        tunnel?.onChange = { [weak self] in self?.tunnelChanged() }
    }

    // MARK: Connecting

    func start() {
        stop()
        attempt += 1
        phase = .connecting
        usedSavedPassword = false
        passwordToSave = nil
        wasConnected = false
        trustedOnce = false
        if let tunnel { tunnel.open() } else { signIn() }
    }

    /// The servers on the way go through the same steps as the last one.
    private func tunnelChanged() {
        guard let tunnel else { return }
        let hop = Server(id: tunnel.hop.id, name: tunnel.hop.name, target: tunnel.hop.target, onTheWayTo: name)
        question = nil
        switch tunnel.state {
        case .closed: break
        case .opening: (server, phase) = (hop, .connecting)
        case .unknownKey(let key): (server, phase) = (hop, .unknownKey(key))
        case .changedKey(let trusted, let presented): (server, phase) = (hop, .changedKey(trusted: trusted, presented: presented))
        case .question(let asked, let canSave):
            server = hop
            question = Question(question: asked, canSave: canSave) { text, save in
                if let text { tunnel.reply(text, save: save) } else { tunnel.close() }
            }
        case .open(.socket(let path)):
            entrance = path
            signIn()
        case .open(.port): break // Not asked for.
        case .failed(let title, let detail):
            stop()
            phase = .ended(title: title, detail: detail)
        }
    }

    private func signIn() {
        server = Server(id: id, name: name, target: target)
        phase = .connecting
        trustedOnce = tunnel?.trustedOnce ?? false
        if let trusted = keys.lookup(host: target.host, port: target.port) {
            launch(pinnedTo: trusted)
        } else {
            let current = attempt
            Task {
                do {
                    let presented = try await HostKeyProbe.run(target, through: entrance)
                    if current == attempt { phase = .unknownKey(presented) }
                } catch {
                    if current == attempt { fail(error) }
                }
            }
        }
    }

    /// The user compared the fingerprint and said yes.
    func trust(_ presented: HostKey, remember: Bool) {
        guard case .unknownKey(presented) = phase else { return }
        if server.onTheWayTo != nil { tunnel?.trust(presented, remember: remember); return }
        // Another tab may have settled this meanwhile. "Once" is no way around a changed key.
        if case .changed(let trusted) = judgeHostKey(presented: presented, trusted: keys.lookup(host: target.host, port: target.port)) {
            phase = .changedKey(trusted: trusted, presented: presented)
            return
        }
        do {
            if remember { try keys.trust(host: target.host, port: target.port, key: presented) }
            if !remember { trustedOnce = true }
            launch(pinnedTo: presented)
        } catch { fail(error) }
    }

    /// ssh itself enforces the pinned key, so a server that changes between the
    /// question and the connection is still refused.
    private func launch(pinnedTo key: HostKey) {
        phase = .connecting
        self.key = key
        do {
            // Never directly instead: that could be another machine entirely.
            if tunnel != nil, entrance == nil { throw ConnectionProblem(message: "The way to this server isn't open.") }
            let folder = try PrivateFolder()
            let knownHosts = try folder.write(knownHostsFor(key: key), to: "known_hosts")
            let current = attempt
            let askpass = try Askpass(helper: Self.helper, folder: folder) { [weak self] request in
                await self?.handle(request, attempt: current)
            }
            self.folder = folder
            self.askpass = askpass
            try terminal.run(SSHCommand.program, SSHCommand.session(target, key: key, knownHosts: knownHosts, extra: options, tunneled: tunnel != nil),
                             environment: SSHCommand.environment(askpass: askpass, through: entrance))
        } catch { fail(error) }
    }

    static let helper = (Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0]))
        .resolvingSymlinksInPath().deletingLastPathComponent().appending(path: "fairlead-askpass").path

    // MARK: ssh's questions

    private func handle(_ request: Askpass.Request, attempt current: Int) async -> String? {
        guard current == attempt, let ssh = terminal.processID, ProcessTree.isDescendant(request.pid, of: ssh) else { return nil }
        switch request.kind {
        case .connected:
            signedIn()
            return nil
        case .question(let prompt):
            return await answer(SSHQuestion(prompt))
        }
    }

    private func answer(_ asked: SSHQuestion) async -> String? {
        passwordToSave = nil // asked again, so the last one was wrong
        if asked.isAccountPassword, !usedSavedPassword {
            usedSavedPassword = true // once only, or a stale password could lock the account
            if let saved = try? savedPassword() { return saved }
        }
        question?.answer(nil, false)
        return await withCheckedContinuation { reply in
            question = Question(question: asked, canSave: asked.isAccountPassword && savePassword != nil) { [weak self] text, save in
                if save { self?.passwordToSave = text }
                reply.resume(returning: text)
            }
        }
    }

    func reply(_ text: String, save: Bool) {
        guard let current = question else { return }
        question = nil
        current.answer(text, save && current.canSave)
        terminal.focus()
    }

    func cancelQuestion() {
        stop()
        phase = .ended(title: "Not connected", detail: "You cancelled signing in.")
    }

    private func signedIn() {
        wasConnected = true
        phase = .connected
        if let password = passwordToSave { try? savePassword?(password) }
        passwordToSave = nil
        terminal.focus()
        guard !openingCommand.isEmpty else { return }
        let current = attempt
        Task {
            // Give the server a moment to start its shell.
            try? await Task.sleep(for: .milliseconds(600))
            if current == attempt, phase == .connected { terminal.type(openingCommand + "\r") }
        }
    }

    // MARK: Ending

    private func processEnded(_ code: Int32?) {
        cleanUp()
        let current = attempt
        if wasConnected {
            // If a server on the way is what failed, the tunnel says so in a moment.
            Task {
                if code == 255 { try? await Task.sleep(for: .seconds(1)) }
                if current == attempt { closeTunnel() }
            }
            phase = code == 255 ? .ended(title: "Connection lost", detail: "The server stopped answering or closed the connection.")
                : .ended(title: "Session ended", detail: "")
            return
        }
        // ssh gave up before signing in. If that's because the key changed, say so.
        phase = .ended(title: "Couldn't connect", detail: "See the message from ssh above.")
        guard let key else { return closeTunnel() }
        Task {
            let presented = try? await HostKeyProbe.run(target, trusted: key, through: entrance)
            guard current == attempt else { return }
            if let reason = tunnel?.unreachable { phase = .ended(title: "Couldn't connect", detail: reason) }
            closeTunnel()
            guard let presented, case .changed(let trusted) = judgeHostKey(presented: presented, trusted: key) else { return }
            phase = .changedKey(trusted: trusted, presented: presented)
        }
    }

    private func fail(_ error: any Error) {
        let reason = tunnel?.unreachable ?? (error as? ProbeError)?.message ?? userMessage(error)
        stop()
        phase = .ended(title: "Couldn't connect", detail: reason)
    }

    func dismissBlocked() {
        if case .changedKey = phase { phase = .ended(title: "Blocked", detail: "The server's host key has changed.") }
        if case .unknownKey = phase { closeTunnel(); phase = .ended(title: "Not connected", detail: "You didn't trust the server's host key.") }
    }

    func stop() {
        attempt += 1
        terminal.stop()
        cleanUp()
        closeTunnel()
    }

    private func closeTunnel() {
        entrance = nil
        tunnel?.close()
    }

    private func cleanUp() {
        let open = question
        question = nil
        open?.answer(nil, false)
        passwordToSave = nil
        askpass?.stop()
        askpass = nil
        folder?.remove()
        folder = nil
    }

    var isActive: Bool { if case .ended = phase { false } else { true } }
}
