import Foundation
import Observation

/// A saved SSH connection on the way to another server, with its own way to sign in.
@MainActor
public struct SSHHop {
    public let id: String, name: String, target: SSHTarget
    /// From `sshOptionArguments`.
    let options: [String]
    let savedPassword: () throws -> String?
    let savePassword: ((String) throws -> Void)?

    public init(id: String, name: String, target: SSHTarget, options: [String] = [],
                savedPassword: @escaping () throws -> String?, savePassword: ((String) throws -> Void)? = nil) {
        self.id = id; self.name = name; self.target = target; self.options = options
        self.savedPassword = savedPassword; self.savePassword = savePassword
    }
}

public struct TunnelProblem: LocalizedError {
    public let message: String
    public var errorDescription: String? { message }
}

extension Library {
    /// The servers to go through, first the one that is reached directly.
    ///
    /// Throws rather than leaving one out: without it, the same address could be
    /// another machine entirely.
    ///
    /// - Parameter tunnel: the connection's effective `.tunnel`.
    public func route(through tunnel: String?, for name: String) throws -> [SSHHop] {
        var route: [SSHHop] = [], next = tunnel ?? "", from = name
        while !next.isEmpty {
            let id = next
            guard id != Field.missingTunnel, let item = self[id], item.kind == .ssh else {
                throw TunnelProblem(message: "\(from) should connect through another connection, which was deleted. Choose a new one under Edit, Session.")
            }
            // The core refuses these too, but a loop here would never end.
            guard route.count < 8, !route.contains(where: { $0.id == id }) else {
                throw TunnelProblem(message: "\(name) would connect through too many other connections.")
            }
            let settings = try effective(for: id)
            route.insert(SSHHop(
                id: id, name: item.name, target: SSHTarget(host: item.host, port: item.port, user: settings[.username] ?? ""),
                options: try sshOptionArguments(text: settings[.sshOptions] ?? ""),
                savedPassword: { self.isUnchanged(item) ? try self.savedPassword(for: id) : nil },
                savePassword: { password in
                    if let now = self[id], self.isUnchanged(item) { try self.save(now, password: .set(password)) }
                }
            ), at: 0)
            (next, from) = (settings[.tunnel] ?? "", item.name)
        }
        return route
    }

    /// An open tunnel keeps its servers when an item is edited. The item's password
    /// then belongs to another server, and the tunnel's password not to the item.
    private func isUnchanged(_ item: Item) -> Bool {
        guard let now = self[item.id] else { return false }
        return now.host == item.host && now.port == item.port && now.kind == item.kind
    }
}

/// A way to a server through one or more SSH connections.
///
/// Every hop has its own ssh, which signs in and forwards one address: the next
/// hop, or in the end the server itself. Each hop also has its own folder, its own
/// socket for ssh's questions and its own password, and a question only counts if
/// it comes from the ssh of the hop that is signing in right now. So no hop can
/// get at what is meant for another one, whatever its prompts say.
///
/// Between the hops there are only Unix sockets in private folders, which other
/// users of this Mac can't open.
@MainActor @Observable
public final class SSHTunnel {
    /// Where the way to the server starts on this Mac.
    public enum Exit: Sendable, Equatable {
        case socket(String)
        /// On 127.0.0.1. Every program and user on this Mac can connect to it while
        /// the tunnel is open, so prefer the socket where possible.
        case port(UInt16)
        /// Not a way to another server: the last one's own files, over SFTP.
        case files(ByteChannel)
    }
    public enum ExitKind: Sendable { case socket, port, files }

    public enum State: Equatable {
        case closed
        /// Looking at the host key of `hop`, or signing in to it.
        case opening
        /// `hop` isn't known yet. Answer with `trust` or `close`.
        case unknownKey(HostKey)
        /// `hop` shows another key than the approved one. This is the end of it.
        case changedKey(trusted: HostKey, presented: HostKey)
        /// The ssh of `hop` asks something. Answer with `reply` or `close`.
        case question(SSHQuestion, canSave: Bool)
        case open(Exit)
        case failed(title: String, detail: String)
    }

    final class Link {
        let folder: PrivateFolder, askpass: Askpass, process: HopProcess, exit: Exit, log: String, key: HostKey

        init(folder: PrivateFolder, askpass: Askpass, process: HopProcess, exit: Exit, log: String, key: HostKey) {
            self.folder = folder; self.askpass = askpass; self.process = process; self.exit = exit; self.log = log; self.key = key
        }

        func stop() { askpass.stop(); process.stop(); folder.remove() }
        deinit { stop() }
    }

    public private(set) var state = State.closed { didSet { onChange() } }
    /// The server that `state` is about.
    public var hop: SSHHop { hops[index] }
    /// Whether a hop's key was only trusted for now.
    public private(set) var trustedOnce = false
    /// Called after every change of `state`.
    @ObservationIgnored public var onChange: () -> Void = {}

    private let hops: [SSHHop], host: String, port: UInt16, exitKind: ExitKind
    private let keys: HostKeyStore, helper: String
    private var index = 0
    @ObservationIgnored private(set) var links: [Link] = []
    @ObservationIgnored private var answer: CheckedContinuation<String?, Never>?
    @ObservationIgnored private var usedSavedPassword = false
    /// `hop` got a password and hasn't let us in yet, or ended without doing so.
    @ObservationIgnored public private(set) var sentPassword = false
    /// Keys trusted for now, by hop.
    @ObservationIgnored private var keysForNow: [Int: HostKey] = [:]
    @ObservationIgnored private var passwordToSave: String?
    /// Goes up with every start and stop, so late answers from an earlier try are ignored.
    @ObservationIgnored private var attempt = 0

    /// - Parameters:
    ///   - hops: from `Library.route`, at least one.
    ///   - host: the server to reach, as the last hop knows it.
    ///   - helper: the path of fairlead-askpass.
    public init(through hops: [SSHHop], to host: String, port: UInt16, exit: ExitKind = .socket, keys: HostKeyStore, helper: String) {
        precondition(!hops.isEmpty)
        self.hops = hops; self.host = host; self.port = port; exitKind = exit; self.keys = keys; self.helper = helper
    }

    /// Signs in to the last of these servers for its files.
    public convenience init(toFilesOf hops: [SSHHop], keys: HostKeyStore, helper: String) {
        self.init(through: hops, to: "", port: 0, exit: .files, keys: keys, helper: helper)
    }

    /// Whether `hop` is the server that the user wants, and not one on the way to it.
    public var isAtDestination: Bool { exitKind == .files && index == hops.count - 1 }

    // MARK: Opening

    /// - Parameter again: for the same session after it dropped. Keys that were only trusted
    ///   for now still count, and any other key is a changed one.
    public func open(again: Bool = false) {
        tearDown()
        if !again { keysForNow = [:] }
        trustedOnce = !keysForNow.isEmpty
        enter(0)
    }

    /// Ends every hop. Also the answer "no" to any question.
    public func close() {
        tearDown()
        state = .closed
    }

    private func enter(_ next: Int) {
        index = next
        usedSavedPassword = false
        passwordToSave = nil
        sentPassword = false
        state = .opening
        if let trusted = keys.lookup(host: hop.target.host, port: hop.target.port) ?? keysForNow[next] { return launch(pinnedTo: trusted) }
        let current = attempt, target = hop.target, socket = entrance
        Task {
            do {
                let presented = try await HostKeyProbe.run(target, through: socket)
                if current == attempt { state = .unknownKey(presented) }
            } catch {
                if current == attempt { fail((error as? ProbeError)?.message ?? userMessage(error)) }
            }
        }
    }

    /// The exit of the hop before this one.
    private var entrance: String? {
        guard index > 0, case .socket(let path) = links[index - 1].exit else { return nil }
        return path
    }

    /// The user compared the fingerprint and said yes.
    public func trust(_ presented: HostKey, remember: Bool) {
        guard case .unknownKey(presented) = state else { return }
        // Another tab may have settled this meanwhile. "Once" is no way around a changed key.
        if case .changed(let trusted) = judgeHostKey(presented: presented, trusted: keys.lookup(host: hop.target.host, port: hop.target.port)) {
            return finish(.changedKey(trusted: trusted, presented: presented))
        }
        do {
            if remember { try keys.trust(host: hop.target.host, port: hop.target.port, key: presented) } else {
                trustedOnce = true
                keysForNow[index] = presented
            }
        } catch { return fail(userMessage(error)) }
        launch(pinnedTo: presented)
    }

    /// ssh itself enforces the pinned key, as for a direct connection.
    private func launch(pinnedTo key: HostKey) {
        state = .opening
        do {
            let folder = try PrivateFolder(), current = attempt, at = index, socket = entrance
            // `enter` only gets here once the hop before has a socket. Never go directly instead.
            guard at == 0 || socket != nil else { throw POSIXError(.ENOTCONN) }
            let last = at == hops.count - 1
            var theirs: ByteChannel?
            let exit: Exit
            switch exitKind {
            case .port where last: exit = .port(try Self.freePort())
            case .files where last:
                let pair = try ByteChannel.pair()
                (exit, theirs) = (.files(pair.ours), pair.theirs)
            default: exit = .socket(try Self.plain(folder.path) + "/out")
            }
            let knownHosts = try folder.write(knownHostsFor(key: key), to: "known_hosts"), log = try folder.write("", to: "log")
            let askpass = try Askpass(helper: helper, folder: folder) { [weak self] request in
                await self?.handle(request, of: at, attempt: current)
            }
            let next = last ? (host, port) : (hops[at + 1].target.host, hops[at + 1].target.port)
            let arguments = theirs != nil
                ? SSHCommand.files(hop.target, key: key, knownHosts: knownHosts, extra: hop.options, tunneled: at > 0)
                : SSHCommand.hop(hop.target, key: key, knownHosts: knownHosts, exit: exit, to: next.0, port: next.1, extra: hop.options, tunneled: at > 0)
            let process = try HopProcess(arguments, environment: SSHCommand.environment(askpass: askpass, through: socket), log: log, data: theirs) { [weak self] in
                Task { @MainActor in self?.ended(at, attempt: current) }
            }
            links.append(Link(folder: folder, askpass: askpass, process: process, exit: exit, log: log, key: key))
        } catch { fail(userMessage(error)) }
    }

    /// ssh gives some characters in the path of a socket a meaning of their own.
    private static func plain(_ path: String) throws -> String {
        guard path.wholeMatch(of: /[A-Za-z0-9\/._+-]+/) != nil else {
            throw TunnelProblem(message: "Fairlead can't connect through another server because the path of this Mac's temporary folder contains unusual characters.")
        }
        return path
    }

    /// Another program could still take the port before ssh does. Then ssh gives up.
    private static func freePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { Darwin.close(fd) }
        var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let done = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0 }
        }
        guard done else { throw POSIXError(.EADDRNOTAVAIL) }
        return UInt16(bigEndian: address.sin_port)
    }

    // MARK: ssh's questions

    private func handle(_ request: Askpass.Request, of at: Int, attempt current: Int) async -> String? {
        // Only the hop that is signing in, and only from its own ssh.
        guard current == attempt, at == index, links.count == at + 1, links[at].process.isRunning,
              ProcessTree.isDescendant(request.pid, of: links[at].process.pid) else { return nil }
        if case .open = state { return nil }
        switch request.kind {
        case .connected:
            signedIn()
            return nil
        case .question(let prompt):
            let asked = SSHQuestion(prompt)
            passwordToSave = nil // asked again, so the last one was wrong
            if asked.isAccountPassword, !usedSavedPassword {
                usedSavedPassword = true // once only, or a stale password could lock the account
                if let saved = try? hop.savedPassword() {
                    sentPassword = true
                    return saved
                }
            }
            answer?.resume(returning: nil)
            return await withCheckedContinuation {
                answer = $0
                state = .question(asked, canSave: asked.isAccountPassword && hop.savePassword != nil)
            }
        }
    }

    public func reply(_ text: String, save: Bool) {
        guard case .question(let asked, let canSave) = state, let answer else { return }
        if asked.isAccountPassword { sentPassword = true }
        self.answer = nil
        if save, canSave { passwordToSave = text }
        state = .opening
        answer.resume(returning: text)
    }

    private func signedIn() {
        if let password = passwordToSave { try? hop.savePassword?(password) }
        passwordToSave = nil
        sentPassword = false
        if index == hops.count - 1 { state = .open(links[index].exit) } else { enter(index + 1) }
    }

    // MARK: Ending

    private func ended(_ at: Int, attempt current: Int) {
        guard current == attempt, links.indices.contains(at) else { return }
        var signedIn = at < index
        if case .open = state { signedIn = true }
        if signedIn {
            index = at
            if isAtDestination { return finish(.failed(title: "Connection lost", detail: "The server stopped answering or closed the connection.")) }
            return finish(.failed(title: "Connection lost", detail: "The connection to \(hop.name), which this one goes through, has ended."))
        }
        // ssh gave up before signing in. If that's because the key changed, say so.
        answer?.resume(returning: nil)
        answer = nil
        state = .opening
        let key = links[at].key, target = hop.target, socket = entrance, reason = said(by: at)
        Task {
            let presented = try? await HostKeyProbe.run(target, trusted: key, through: socket)
            guard current == attempt else { return }
            if let presented, case .changed(let trusted) = judgeHostKey(presented: presented, trusted: key) {
                finish(.changedKey(trusted: trusted, presented: presented))
            } else { fail(reason) }
        }
    }

    private func said(by at: Int) -> String {
        HostKeyProbe.explain((try? String(contentsOfFile: links[at].log, encoding: .utf8)) ?? "").replacing(hostKeyAlias(), with: hops[at].target.host)
    }

    /// Why the hop before couldn't reach the server, which only that hop's ssh knows.
    public var unreachable: String? {
        let last = if case .open = state { index } else { index - 1 }
        guard links.indices.contains(last) else { return nil }
        let log = (try? String(contentsOfFile: links[last].log, encoding: .utf8)) ?? ""
        guard let line = log.split(whereSeparator: \.isNewline).last(where: { $0.contains("open failed: ") }),
              let reason = line.split(separator: "open failed: ", maxSplits: 1).last else { return nil }
        return "\(hops[last].name) couldn't reach the next server: \(HostKeyProbe.explain(String(reason)))"
    }

    private func fail(_ detail: String) {
        finish(.failed(title: "Couldn't connect to \(hop.name)", detail: unreachable ?? detail))
    }

    private func finish(_ end: State) {
        tearDown()
        state = end
    }

    private func tearDown() {
        attempt += 1
        answer?.resume(returning: nil)
        answer = nil
        passwordToSave = nil
        links.forEach { $0.stop() }
        links = []
    }
}
