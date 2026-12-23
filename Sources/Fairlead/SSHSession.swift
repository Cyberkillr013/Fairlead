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
        let question: SSHQuestion
        let canSave: Bool
        fileprivate let answer: CheckedContinuation<String?, Never>
    }

    let id: String, name: String
    let target: SSHTarget
    let terminal = TerminalHost()
    private(set) var phase = Phase.connecting
    private(set) var question: Question?
    /// The key this connection is pinned to, once approved.
    private(set) var key: HostKey?
    private(set) var trustedOnce = false

    private let keys: HostKeyStore
    private let options: [String], openingCommand: String
    private let savedPassword: () throws -> String?
    private let savePassword: ((String) throws -> Void)?
    private var askpass: Askpass?
    private var folder: PrivateFolder?
    private var usedSavedPassword = false
    private var passwordToSave: String?
    private var wasConnected = false
    /// Goes up with every start, so late answers from an earlier try are ignored.
    private var attempt = 0

    init(id: String, name: String, target: SSHTarget, keys: HostKeyStore, options: [String] = [], openingCommand: String = "",
         savedPassword: @escaping () throws -> String?, savePassword: ((String) throws -> Void)?) {
        self.id = id; self.name = name; self.target = target; self.keys = keys
        self.options = options; self.openingCommand = openingCommand
        self.savedPassword = savedPassword; self.savePassword = savePassword
        terminal.onExit = { [weak self] code in self?.processEnded(code) }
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
        if let trusted = keys.lookup(host: target.host, port: target.port) {
            launch(pinnedTo: trusted)
        } else {
            let current = attempt
            Task {
                do {
                    let presented = try await HostKeyProbe.run(target)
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
        // Another tab may have settled this meanwhile. "Once" is no way around a changed key.
        if case .changed(let trusted) = judgeHostKey(presented: presented, trusted: keys.lookup(host: target.host, port: target.port)) {
            phase = .changedKey(trusted: trusted, presented: presented)
            return
        }
        do {
            if remember { try keys.trust(host: target.host, port: target.port, key: presented) }
            trustedOnce = !remember
            launch(pinnedTo: presented)
        } catch { fail(error) }
    }

    /// ssh itself enforces the pinned key, so a server that changes between the
    /// question and the connection is still refused.
    private func launch(pinnedTo key: HostKey) {
        phase = .connecting
        self.key = key
        do {
            let folder = try PrivateFolder()
            let knownHosts = try folder.write(knownHostsFor(key: key), to: "known_hosts")
            let current = attempt
            let askpass = try Askpass(helper: Self.helper, folder: folder) { [weak self] request in
                await self?.handle(request, attempt: current)
            }
            self.folder = folder
            self.askpass = askpass
            try terminal.run(SSHCommand.program, SSHCommand.session(target, key: key, knownHosts: knownHosts, extra: options),
                             environment: SSHCommand.environment(askpass: askpass))
        } catch { fail(error) }
    }

    private static let helper = (Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0]))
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
        question?.answer.resume(returning: nil)
        return await withCheckedContinuation {
            question = Question(question: asked, canSave: asked.isAccountPassword && savePassword != nil, answer: $0)
        }
    }

    func reply(_ text: String, save: Bool) {
        guard let current = question else { return }
        question = nil
        if save, current.canSave { passwordToSave = text }
        current.answer.resume(returning: text)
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
        if wasConnected {
            phase = code == 255 ? .ended(title: "Connection lost", detail: "The server stopped answering or closed the connection.")
                : .ended(title: "Session ended", detail: "")
            return
        }
        // ssh gave up before signing in. If that's because the key changed, say so.
        phase = .ended(title: "Couldn't connect", detail: "See the message from ssh above.")
        guard let key else { return }
        let current = attempt
        Task {
            guard let presented = try? await HostKeyProbe.run(target, trusted: key), current == attempt,
                  case .changed(let trusted) = judgeHostKey(presented: presented, trusted: key) else { return }
            phase = .changedKey(trusted: trusted, presented: presented)
        }
    }

    private func fail(_ error: any Error) {
        cleanUp()
        phase = .ended(title: "Couldn't connect", detail: (error as? ProbeError)?.message ?? userMessage(error))
    }

    func dismissBlocked() {
        if case .changedKey = phase { phase = .ended(title: "Blocked", detail: "The server's host key has changed.") }
        if case .unknownKey = phase { phase = .ended(title: "Not connected", detail: "You didn't trust the server's host key.") }
    }

    func stop() {
        attempt += 1
        terminal.stop()
        cleanUp()
    }

    private func cleanUp() {
        question?.answer.resume(returning: nil)
        question = nil
        passwordToSave = nil
        askpass?.stop()
        askpass = nil
        folder?.remove()
        folder = nil
    }

    var isActive: Bool { if case .ended = phase { false } else { true } }
}
