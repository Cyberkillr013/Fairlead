import Foundation
import Synchronization
import Testing
@testable import FairleadKit

// Real ssh through real servers on 127.0.0.1. All names, keys and passwords are fake.
// Every server has its own password, and its log shows whatever it was sent.

private let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
private let fakeServer = root + "/Tests/FakeSSHServer/target/debug/fake-ssh-server"
private let helper = root + "/.build/debug/fairlead-askpass"

private struct Problem: Error, CustomStringConvertible { let description: String }

private func read(_ path: String) -> String { (try? Data(contentsOf: URL(filePath: path))).map { String(decoding: $0, as: UTF8.self) } ?? "" }

@MainActor private func eventually(_ seconds: Double = 8, _ done: () -> Bool) async -> Bool {
    let deadline = Date.now + seconds
    while !done() {
        if .now > deadline { return false }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return true
}

private func isGone(_ pid: pid_t) -> Bool { kill(pid, 0) != 0 && errno == ESRCH }

/// A program with its output in a file. Stopped when released.
private final class Running {
    let process = Process(), input = Pipe(), log: String
    var output: String { read(log) }

    init(_ program: String, _ arguments: [String], environment: [String: String]? = nil, in folder: PrivateFolder) throws {
        guard FileManager.default.isExecutableFile(atPath: program) else { throw Problem(description: "\(program) isn't built. Run ./Scripts/test.sh.") }
        log = try folder.write("", to: "log-\(UUID())")
        process.executableURL = URL(filePath: program)
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardInput = input
        let file = try FileHandle(forWritingTo: URL(filePath: log))
        try file.seekToEnd()
        process.standardOutput = file
        process.standardError = file
        try process.run()
    }

    @MainActor func finish(_ seconds: Double = 12) async throws -> Int32 {
        guard await eventually(seconds, { !process.isRunning }) else { throw Problem(description: "still running: \(output)") }
        return process.terminationStatus
    }

    func stop() {
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }
    deinit { stop() }
}

/// A fake server that also forwards.
private struct Server {
    let running: Running, port: UInt16, password: String, key: HostKey
    var log: [String] { running.output.split(separator: "\n").dropFirst().map(String.init) }
    var wasReached: Bool { log.contains("connection") }
    /// Every password that anyone sent to it.
    var received: Set<String> { Set(log.filter { $0.hasPrefix("received ") }.map { String($0.dropFirst(9)) }) }
}

private final class Vault: PasswordVault {
    let secrets = Mutex<[String: String]>([:])
    func password(for id: String) throws -> String? { secrets.withLock { $0[id] } }
    func setPassword(_ password: String, for id: String) throws { secrets.withLock { $0[id] = password } }
    func deletePassword(for id: String) throws { secrets.withLock { $0[id] = nil } }
    func storedIDs() throws -> Set<String> { secrets.withLock { Set($0.keys) } }
}

@MainActor private final class Lab {
    let folder: PrivateFolder, keys: HostKeyStore, library: Library
    /// What the user of the tunnel saw: the hop and the kind of state.
    private(set) var seen: [String] = []
    private(set) var tunnel: SSHTunnel?

    init() throws {
        folder = try PrivateFolder()
        keys = try HostKeyStore.open(path: folder.path + "/keys.json")
        library = try Library(path: folder.path + "/connections.json", vault: Vault())
    }

    func key() async throws -> (path: String, key: HostKey) {
        let path = folder.path + "/key-\(UUID())"
        let made = try Running("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", "fake", "-f", path], in: folder)
        guard try await made.finish() == 0 else { throw Problem(description: made.output) }
        return (path, try #require(parsePresentedKey(knownHosts: "x " + read(path + ".pub"))))
    }

    /// - Parameter trusted: `nil` for a server whose key was never approved.
    func server(_ password: String, trusted: Bool? = true) async throws -> Server {
        let (path, key) = try await key()
        let running = try Running(fakeServer, [path, password, "jump"], in: folder)
        guard await eventually(8, { running.output.contains("\n") }), let port = UInt16(running.output.prefix { $0 != "\n" }) else {
            throw Problem(description: "the fake server didn't start: \(running.output)")
        }
        if let trusted { try keys.trust(host: "127.0.0.1", port: port, key: trusted ? key : await self.key().key) }
        return Server(running: running, port: port, password: password, key: key)
    }

    /// Saves connections that go through each other, the first one reached directly.
    /// Returns their ids.
    func save(_ servers: [(name: String, server: Server)], passwords: Bool = true) throws -> [String] {
        var ids: [String] = []
        for (name, server) in servers {
            var item = Item(new: .ssh, name: name, host: "127.0.0.1", own: [.username: "user-\(name)"])
            item.port = server.port
            item.own[.tunnel] = ids.last
            ids.append(try library.save(item, password: passwords ? .set(server.password) : .ask))
        }
        return ids
    }

    /// Opens the way to the last of these connections, as the app does.
    @discardableResult
    func open(_ ids: [String], exit: SSHTunnel.ExitKind = .socket) throws -> SSHTunnel {
        let id = try #require(ids.last), item = try #require(library[id])
        let tunnel = SSHTunnel(through: try library.route(through: library.effective(for: id)[.tunnel], for: item.name),
                               to: item.host, port: item.port, exit: exit, keys: keys, helper: helper)
        tunnel.onChange = { [weak self, weak tunnel] in
            guard let self, let tunnel else { return }
            let what = switch tunnel.state {
            case .closed: "closed"
            case .opening: "opening"
            case .unknownKey: "unknown"
            case .changedKey: "changed"
            case .question(let asked, _): asked.isAccountPassword ? "password" : "question"
            case .open: "open"
            case .failed: "failed"
            }
            if self.seen.last != "\(tunnel.hop.name) \(what)" { self.seen.append("\(tunnel.hop.name) \(what)") }
        }
        self.tunnel = tunnel
        tunnel.open()
        return tunnel
    }

    func saw(_ what: String) async -> Bool { await eventually { seen.contains(what) } }

    func socket() throws -> String {
        guard case .open(.socket(let path)) = tunnel?.state else { throw Problem(description: "not open: \(String(describing: tunnel?.state)) \(seen)") }
        return path
    }
}

/// The last ssh, put together as the app does it.
@MainActor private final class Last {
    let ssh: Running
    private let folder: PrivateFolder, askpass: Askpass
    private final class Shared: Sendable { let pid = Mutex<pid_t>(0), connected = Mutex(false) }
    private let shared = Shared()

    init(_ server: Server, pinned key: HostKey? = nil, name: String = "user-end", through socket: String, password: String, lab: Lab,
         config: String = "/dev/null") throws {
        folder = try PrivateFolder()
        let key = key ?? server.key, known = try folder.write(knownHostsFor(key: key), to: "known_hosts")
        askpass = try Askpass(helper: helper, folder: folder) { [shared] request in
            while shared.pid.withLock({ $0 }) == 0 { try? await Task.sleep(for: .milliseconds(5)) }
            guard ProcessTree.isDescendant(request.pid, of: shared.pid.withLock { $0 }) else { return nil }
            if case .question(let prompt) = request.kind { return SSHQuestion(prompt).isAccountPassword ? password : nil }
            shared.connected.withLock { $0 = true }
            return nil
        }
        ssh = try Running(SSHCommand.program, ["-tt", "-F", config] + SSHCommand.session(
            SSHTarget(host: "127.0.0.1", port: server.port, user: name), key: key, knownHosts: known, tunneled: true),
            environment: SSHCommand.environment(askpass: askpass, through: socket), in: lab.folder)
        shared.pid.withLock { $0 = ssh.process.processIdentifier }
    }

    func connected() async -> Bool { await eventually { shared.connected.withLock { $0 } } }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct TunnelTests {
    // MARK: Getting there

    @Test(arguments: [1, 2]) func connectsAndEveryServerGetsOnlyItsOwnPassword(hops: Int) async throws {
        let lab = try Lab()
        var way: [(name: String, server: Server)] = []
        for n in 1...hops { way.append(("jump\(n)", try await lab.server("Fake-Jump\(n)-Passw0rd"))) }
        let end = try await lab.server("Fake-End-Passw0rd")
        let ids = try lab.save(way + [("end", end)])
        let tunnel = try lab.open(ids)
        #expect(await lab.saw("jump\(hops) open"), "\(lab.seen) \(tunnel.state)")
        #expect(!end.wasReached, "not before it's asked for")

        let socket = try lab.socket()
        #expect(try permissions(socket) == 0o600)
        // The key belongs to the server itself, not to the way there.
        #expect(try await HostKeyProbe.run(SSHTarget(host: "127.0.0.1", port: end.port, user: "x"), through: socket) == end.key)
        let own = try #require(try lab.library.savedPassword(for: ids[hops]))
        let last = try Last(end, through: socket, password: own, lab: lab)
        #expect(await last.connected(), "\(last.ssh.output)")
        #expect(await eventually { last.ssh.output.contains("FAKE SERVER READY") })

        for (name, server) in way + [("end", end)] {
            #expect(server.received == [server.password], "\(name)")
            #expect(server.log.filter { $0.hasPrefix("password") || $0.hasPrefix("keyboard") }.allSatisfy { $0.hasSuffix(" user-\(name)") }, "\(name)")
        }
        // Each one only forwards to the next.
        for (n, hop) in way.enumerated() {
            let next = n + 1 < way.count ? way[n + 1].server : end
            #expect(Set(hop.server.log.filter { $0.hasPrefix("forward") }) == ["forward 127.0.0.1:\(next.port)"])
        }
        #expect(!lab.seen.contains { $0.hasSuffix("password") }, "saved, so nothing to ask")
        try last.ssh.input.fileHandleForWriting.write(contentsOf: Data("exit\r".utf8))
        #expect(try await last.ssh.finish() == 0)
    }

    @Test func unknownKeysAreAskedAboutInOrder() async throws {
        let lab = try Lab(), a = try await lab.server("Fake-A", trusted: nil), b = try await lab.server("Fake-B", trusted: nil)
        let end = try await lab.server("Fake-End", trusted: nil)
        let tunnel = try lab.open(lab.save([("a", a), ("b", b), ("end", end)]))
        #expect(await lab.saw("a unknown"))
        #expect(tunnel.state == .unknownKey(a.key))
        #expect(a.received.isEmpty && !a.running.output.contains("user-a"), "nothing was sent before the answer")
        #expect(!b.wasReached)
        tunnel.trust(b.key, remember: true) // Another server's key is no answer.
        #expect(tunnel.state == .unknownKey(a.key))
        tunnel.trust(a.key, remember: true)

        #expect(await lab.saw("b unknown"))
        #expect(tunnel.state == .unknownKey(b.key))
        #expect(b.received.isEmpty && !end.wasReached)
        tunnel.trust(b.key, remember: false)
        #expect(await lab.saw("b open"))
        #expect(tunnel.trustedOnce)
        #expect(try await HostKeyProbe.run(SSHTarget(host: "127.0.0.1", port: end.port, user: ""), through: lab.socket()) == end.key)

        #expect(lab.keys.lookup(host: "127.0.0.1", port: a.port)?.key == a.key.key)
        #expect(lab.keys.lookup(host: "127.0.0.1", port: b.port) == nil, "only trusted this once")
    }

    @Test func sayingNoToAKeyEndsIt() async throws {
        let lab = try Lab(), a = try await lab.server("Fake-A", trusted: nil), end = try await lab.server("Fake-End")
        let tunnel = try lab.open(lab.save([("a", a), ("end", end)]))
        #expect(await lab.saw("a unknown"))
        tunnel.close()
        tunnel.trust(a.key, remember: true)
        #expect(tunnel.state == .closed && tunnel.links.isEmpty)
        #expect(lab.keys.lookup(host: "127.0.0.1", port: a.port) == nil)
        #expect(a.received.isEmpty && !end.wasReached)
    }

    // MARK: Changed keys

    @Test(arguments: [0, 1]) func changedKeyOfAHopBlocks(which: Int) async throws {
        let lab = try Lab()
        let a = try await lab.server("Fake-A", trusted: which != 0), b = try await lab.server("Fake-B", trusted: which != 1), end = try await lab.server("Fake-End")
        let name = ["a", "b"][which], bad = [a, b][which]
        let tunnel = try lab.open(lab.save([("a", a), ("b", b), ("end", end)]))
        #expect(await lab.saw("\(name) changed"), "\(lab.seen)")
        guard case .changedKey(let trusted, let presented) = tunnel.state else { Issue.record("\(tunnel.state)"); return }
        #expect(presented == bad.key && trusted.key != bad.key.key)
        #expect(bad.received.isEmpty && !bad.running.output.contains("user-"), "neither password nor username")
        #expect(!end.wasReached)
        if which == 0 { #expect(!b.wasReached) }
        tunnel.trust(presented, remember: true) // There is no way around it.
        #expect(tunnel.links.isEmpty)
        if case .changedKey = tunnel.state {} else { Issue.record("\(tunnel.state)") }
        #expect(lab.keys.lookup(host: "127.0.0.1", port: bad.port)?.key == trusted.key)
    }

    @Test func changedKeyOfTheLastServerBlocks() async throws {
        let lab = try Lab(), a = try await lab.server("Fake-A"), end = try await lab.server("Fake-End", trusted: false)
        try lab.open(lab.save([("a", a), ("end", end)]))
        #expect(await lab.saw("a open"))
        let trusted = try #require(lab.keys.lookup(host: "127.0.0.1", port: end.port))
        // ssh has a setting that switches the check off behind a proxy.
        let lax = try lab.folder.write("Host *\n  NoHostAuthenticationForProxyCommand yes\n  StrictHostKeyChecking no\n", to: "lax")
        for config in ["/dev/null", lax] {
            let last = try Last(end, pinned: trusted, through: lab.socket(), password: end.password, lab: lab, config: config)
            #expect(try await last.ssh.finish() == 255)
            #expect(last.ssh.output.contains("Host key verification failed"), "\(last.ssh.output)")
        }
        #expect(end.received.isEmpty && !end.running.output.contains("user-end"))
        // How the app finds out what happened, over the same way.
        let presented = try await HostKeyProbe.run(SSHTarget(host: "127.0.0.1", port: end.port, user: ""), trusted: trusted, through: lab.socket())
        #expect(judgeHostKey(presented: presented, trusted: trusted) == .changed(trusted: trusted))
    }

    /// The setting that skips the check behind a proxy, for the ssh of a hop as the app starts it.
    @Test func laxSettingsDoNotHelpAHopWithAChangedKey() async throws {
        let lab = try Lab(), a = try await lab.server("Fake-A"), b = try await lab.server("Fake-B"), end = try await lab.server("Fake-End")
        try lab.open(lab.save([("a", a), ("b", b)]))
        #expect(await lab.saw("a open"))
        let lax = try lab.folder.write("Host *\n  NoHostAuthenticationForProxyCommand yes\n  NoHostAuthenticationForLocalhost yes\n  StrictHostKeyChecking no\n", to: "lax")
        let other = try await lab.key().key, known = try lab.folder.write(knownHostsFor(key: other), to: "known")
        for (server, tunneled) in [(a, false), (b, true)] {
            let before = server.log.count
            let hop = SSHCommand.hop(SSHTarget(host: "127.0.0.1", port: server.port, user: "victim"), key: other, knownHosts: known,
                                     exit: .socket(lab.folder.path + "/out"), to: "127.0.0.1", port: end.port, tunneled: tunneled)
            let ssh = try Running(SSHCommand.program, ["-F", lax] + hop, environment: SSHCommand.environment(askpass: nil, through: lab.socket()), in: lab.folder)
            #expect(try await ssh.finish() == 255)
            #expect(ssh.output.contains("Host key verification failed"), "\(ssh.output)")
            #expect(server.log.count > before, "it did get there")
            #expect(!server.running.output.contains("victim"))
        }
        #expect(!end.wasReached)
    }

    @Test(arguments: [true, false]) func aKeySettledMeanwhileWins(remember: Bool) async throws {
        let lab = try Lab(), a = try await lab.server("Fake-A", trusted: nil), end = try await lab.server("Fake-End")
        let tunnel = try lab.open(lab.save([("a", a), ("end", end)]))
        #expect(await lab.saw("a unknown"))
        let other = try await lab.key().key
        try lab.keys.trust(host: "127.0.0.1", port: a.port, key: other)
        tunnel.trust(a.key, remember: remember)
        guard case .changedKey(let trusted, a.key) = tunnel.state else { Issue.record("\(tunnel.state)"); return }
        #expect(trusted.key == other.key && tunnel.links.isEmpty)
        #expect(a.received.isEmpty && !end.wasReached)
    }

    // MARK: Passwords

    @Test func wrongPasswordIsAskedAgainForTheRightHopAndThenFails() async throws {
        let lab = try Lab(), a = try await lab.server("Fake-A"), end = try await lab.server("Fake-End")
        let ids = try lab.save([("a", a), ("end", end)])
        try lab.library.save(#require(lab.library[ids[0]]), password: .set("Fake-Stale"))
        let tunnel = try lab.open(ids)
        for wrong in ["Fake-Wrong-1", "Fake-Wrong-2"] {
            let asked = await eventually { if case .question = tunnel.state { true } else { false } }
            #expect(asked && tunnel.hop.name == "a", "\(lab.seen) \(tunnel.state)")
            tunnel.reply(wrong, save: true)
        }
        #expect(await eventually {
            if case .question = tunnel.state { tunnel.reply("Fake-Wrong-3", save: false) }
            return lab.seen.contains("a failed")
        }, "\(lab.seen)")
        guard case .failed(let title, let detail) = tunnel.state else { Issue.record("\(tunnel.state)"); return }
        #expect(title.contains("to a") && detail.contains("Permission denied") && !detail.contains("fairlead-host"), "\(title) \(detail)")
        #expect(a.received.contains("Fake-Stale") && !a.received.contains(end.password))
        #expect(!end.wasReached && tunnel.links.isEmpty)
        #expect(try lab.library.savedPassword(for: ids[0]) == "Fake-Stale", "a wrong one is never saved")
    }

    @Test func aTypedPasswordIsSavedForItsOwnHopOnly() async throws {
        let lab = try Lab(), a = try await lab.server("Fake-A"), b = try await lab.server("Fake-B"), end = try await lab.server("Fake-End")
        let ids = try lab.save([("a", a), ("b", b), ("end", end)], passwords: false)
        let tunnel = try lab.open(ids)
        for (name, server) in [("a", a), ("b", b)] {
            #expect(await lab.saw("\(name) password"), "\(lab.seen)")
            #expect(tunnel.hop.name == name)
            tunnel.reply(server.password, save: true)
        }
        #expect(await lab.saw("b open"), "\(lab.seen) \(tunnel.state)")
        #expect(a.received == ["Fake-A"] && b.received == ["Fake-B"])
        #expect(try ids.map { try lab.library.savedPassword(for: $0) } == ["Fake-A", "Fake-B", nil])
    }

    /// The wording is right and it's the real helper, but another ssh is behind it.
    @Test func aHopsSocketOnlyAnswersItsOwnSSH() async throws {
        let lab = try Lab(), a = try await lab.server("Fake-A"), b = try await lab.server("Fake-B"), end = try await lab.server("Fake-End")
        let ids = try lab.save([("a", a), ("b", b), ("end", end)])
        try lab.library.save(#require(lab.library[ids[1]]), password: .ask)
        let tunnel = try lab.open(ids)
        #expect(await lab.saw("b password"))
        #expect(tunnel.links.count == 2 && tunnel.links[0].askpass.socketPath != tunnel.links[1].askpass.socketPath)
        for link in tunnel.links {
            for prompt in ["user-a@fairlead-host's password: ", "user-b@fairlead-host's password: "] {
                let other = try Running(helper, [prompt], environment: SSHCommand.environment(askpass: link.askpass), in: lab.folder)
                #expect(try await other.finish() == 1)
                #expect(other.output.isEmpty)
            }
        }
        #expect(lab.seen.last == "b password", "and the real question is still there")
        #expect(b.received.isEmpty)
    }

    // MARK: Ending

    @Test(arguments: [0, 1]) func aHopThatGoesAwayEndsEverything(which: Int) async throws {
        let lab = try Lab(), a = try await lab.server("Fake-A"), b = try await lab.server("Fake-B"), end = try await lab.server("Fake-End")
        let tunnel = try lab.open(lab.save([("a", a), ("b", b), ("end", end)]))
        #expect(await lab.saw("b open"), "\(lab.seen)")
        let last = try Last(end, through: lab.socket(), password: end.password, lab: lab)
        #expect(await last.connected(), "\(last.ssh.output)")
        let pids = tunnel.links.map(\.process.pid)
        [a, b][which].running.stop()
        #expect(await eventually { if case .failed = tunnel.state { true } else { false } }, "\(tunnel.state)")
        guard case .failed(let title, _) = tunnel.state else { return }
        #expect(title == "Connection lost")
        #expect(try await last.ssh.finish() == 255)
        #expect(await eventually(4) { pids.allSatisfy(isGone) })
    }

    @Test func aServerThatCannotBeReachedIsExplained() async throws {
        let lab = try Lab(), a = try await lab.server("Fake-A"), b = try await lab.server("Fake-B"), end = try await lab.server("Fake-End")
        let ids = try lab.save([("a", a), ("b", b), ("end", end)])
        b.running.stop()
        let tunnel = try lab.open(ids)
        #expect(await lab.saw("b failed"), "\(lab.seen)")
        guard case .failed(_, let detail) = tunnel.state else { return }
        #expect(detail.hasPrefix("a couldn't reach the next server"), "\(detail)")
        #expect(!end.wasReached)
    }

    @Test func nothingIsLeftBehind() async throws {
        let lab = try Lab(), a = try await lab.server("Fake-A"), b = try await lab.server("Fake-B"), end = try await lab.server("Fake-End")
        let ids = try lab.save([("a", a), ("b", b), ("end", end)])
        for close in [true, false] {
            var tunnel: SSHTunnel? = SSHTunnel(through: try lab.library.route(through: ids[1], for: "end"), to: "127.0.0.1", port: end.port,
                                               exit: .port, keys: lab.keys, helper: helper)
            tunnel?.open()
            #expect(await eventually { if case .open = tunnel?.state { true } else { false } }, "\(String(describing: tunnel?.state))")
            let links = try #require(tunnel?.links.map { ($0.process.pid, $0.folder.path) })
            guard links.count == 2, case .open(.port(let port)) = tunnel?.state else { Issue.record("not open"); return }
            #expect(canConnect(port))
            // Released without closing, as when a tab goes away in an unusual way.
            if close { tunnel?.close() }
            tunnel = nil
            #expect(await eventually(4) { links.allSatisfy { isGone($0.0) && !FileManager.default.fileExists(atPath: $0.1) } })
            #expect(!canConnect(port))
        }
    }

    /// The terminal of an app that crashed is closed by macOS.
    @Test func hopsEndWithTheApp() async throws {
        let lab = try Lab(), a = try await lab.server("Fake-A"), end = try await lab.server("Fake-End")
        let tunnel = try lab.open(lab.save([("a", a), ("end", end)]))
        #expect(await lab.saw("a open"))
        let process = try #require(tunnel.links.first?.process)
        process.hangUp()
        #expect(await eventually(4) { isGone(process.pid) })
    }

    // MARK: A port for remote desktop

    @Test func portListensOnThisMacOnly() async throws {
        let lab = try Lab(), a = try await lab.server("Fake-A"), end = try await lab.server("Fake-End")
        let tunnel = try lab.open(lab.save([("a", a), ("end", end)]), exit: .port)
        #expect(await lab.saw("a open"), "\(lab.seen)")
        guard case .open(.port(let port)) = tunnel.state else { Issue.record("\(tunnel.state)"); return }
        // It leads to the right server.
        #expect(try await HostKeyProbe.run(SSHTarget(host: "127.0.0.1", port: port, user: "")) == end.key)
        let pid = try #require(tunnel.links.first?.process.pid)
        let list = try Running("/usr/sbin/lsof", ["-nP", "-a", "-p", String(pid), "-iTCP", "-sTCP:LISTEN", "-Fn"], in: lab.folder)
        _ = try await list.finish()
        #expect(list.output.split(separator: "\n").filter { $0.hasPrefix("n") } == ["n127.0.0.1:\(port)"], "\(list.output)")
    }

    private func canConnect(_ port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0
    }

    // MARK: The route

    @Test func routeUsesEachConnectionsOwnSettings() throws {
        let lab = try Lab(), library = lab.library
        let a = try library.save(Item(new: .ssh, name: "a", host: "a.example", own: [.username: "ann", .sshOptions: "Compression=yes"]), password: .set("Fake-A"))
        let folder = try library.save(Item(new: .folder, name: "Inside", own: [.tunnel: a, .username: "bob"]), password: .set("Fake-Folder"))
        let b = try library.save(Item(new: .ssh, name: "b", host: "b.example", parent: folder))
        let c = try library.save(Item(new: .rdp, name: "c", host: "c.example", parent: folder, own: [.tunnel: b]))
        let route = try library.route(through: library.effective(for: c)[.tunnel], for: "c")
        #expect(route.map(\.name) == ["a", "b"])
        #expect(route.map(\.target.user) == ["ann", "bob"])
        #expect(route.map(\.options) == [["Compression=yes"], []])
        #expect(try route.map { try $0.savedPassword() } == ["Fake-A", "Fake-Folder"])
        #expect(try library.route(through: "", for: "x").isEmpty)
        #expect(try library.route(through: nil, for: "x").isEmpty)
    }

    /// The way was made for the old server, so the item's password isn't for it any more.
    @Test func anEditedHopGivesAndSavesNoPassword() throws {
        let lab = try Lab(), library = lab.library
        let a = try library.save(Item(new: .ssh, name: "a", host: "a.example"), password: .set("Fake-A"))
        let hop = try #require(try library.route(through: a, for: "x").first)
        #expect(try hop.savedPassword() == "Fake-A")
        var item = try #require(library[a])
        item.host = "other.example"
        try library.save(item, password: .set("Fake-Other"))
        #expect(try hop.savedPassword() == nil)
        try hop.savePassword?("Fake-Typed")
        #expect(try library.savedPassword(for: a) == "Fake-Other")
    }

    @Test func missingTunnelIsRefused() throws {
        let lab = try Lab(), library = lab.library
        let a = try library.save(Item(new: .ssh, name: "a", host: "a.example"))
        let b = try library.save(Item(new: .ssh, name: "b", host: "b.example", own: [.tunnel: a]))
        let c = try library.save(Item(new: .ssh, name: "c", host: "c.example", own: [.tunnel: b]))
        let rdp = try library.save(Item(new: .rdp, name: "rdp", host: "d.example"))
        try library.delete(a)
        let tunnel = try library.effective(for: b)[.tunnel]
        #expect(tunnel == Field.missingTunnel)
        #expect(throws: TunnelProblem.self) { try library.route(through: tunnel, for: "b") }
        // Also further up the way, and it says whose setting it is.
        let problem = #expect(throws: TunnelProblem.self) { try library.route(through: library.effective(for: c)[.tunnel], for: "c") }
        #expect(problem?.message.hasPrefix("b should connect") == true)
        for wrong in [rdp, "nobody"] { #expect(throws: TunnelProblem.self) { try library.route(through: wrong, for: "x") } }
    }

    // MARK: ssh's arguments

    @Test func theUsersSettingsCannotLeadAroundTheTunnel() async throws {
        let lab = try Lab(), key = HostKey(algorithm: "ssh-ed25519", key: "AAAA", fingerprint: "", sinceMs: nil)
        let target = SSHTarget(host: "a.example", port: 2222, user: "alice")
        let hop = SSHCommand.hop(target, key: key, knownHosts: "/x/known", exit: .port(5000), to: "2001:db8::7", port: 3389,
                                 extra: ["Compression=yes", "LocalForward=8080 b.example:80", "RemoteForward=1 b.example:1", "DynamicForward=1080"], tunneled: true)
        #expect(hop.contains("Compression=yes") && !hop.contains { $0.contains("b.example") || $0.contains("1080") })
        for proxy in ["ProxyJump evil.example", "ProxyCommand /x/evil"] {
            let config = try lab.folder.write("""
            Host *
              \(proxy)
              ProxyUseFdpass yes
              StrictHostKeyChecking no
              ForkAfterAuthentication yes
              ExitOnForwardFailure no
              GatewayPorts yes
              RemoteCommand evil
              SessionType default
              HostKeyAlias evil
              NoHostAuthenticationForProxyCommand yes

            """, to: "config")
            for arguments in [hop, SSHCommand.session(target, key: key, knownHosts: "/x/known", tunneled: true),
                              SSHCommand.probe(target, prefer: nil, knownHosts: "/x/seen", tunneled: true)] {
                // Before the address there are only "-o", "Name=value" pairs, and nothing in the proxy is the user's.
                #expect(arguments.suffix(2) == ["--", "a.example"])
                #expect(arguments.filter { $0.hasPrefix("ProxyCommand=") } == [#"ProxyCommand=/usr/bin/nc -U "$FAIRLEAD_TUNNEL_SOCKET""#])
                let shown = try Running(SSHCommand.program, ["-G", "-F", config] + arguments, in: lab.folder)
                #expect(try await shown.finish() == 0, "\(shown.output)")
                let lines = shown.output.split(separator: "\n").map(String.init)
                #expect(lines.contains(#"proxycommand /usr/bin/nc -U "$FAIRLEAD_TUNNEL_SOCKET""#), "\(shown.output)")
                #expect(!lines.contains { $0.hasPrefix("proxyjump") } && lines.contains("proxyusefdpass no"))
                #expect(lines.contains("hostkeyalias fairlead-host"))
                #expect(!lines.contains("nohostauthenticationforproxycommand yes"))
                guard arguments == hop else { continue }
                for line in ["stricthostkeychecking true", "exitonforwardfailure yes", "gatewayports no", "sessiontype none", "forkafterauthentication no",
                             "localforward [127.0.0.1]:5000 [2001:db8::7]:3389"] {
                    #expect(lines.contains(line), "\(line)")
                }
                #expect(!lines.contains { $0.contains("remotecommand evil") })
            }
        }
        // Without the socket ssh fails instead of connecting directly.
        let known = try lab.folder.write("", to: "seen"), server = try await lab.server("Fake-A")
        let lost = try Running(SSHCommand.program, SSHCommand.probe(SSHTarget(host: "127.0.0.1", port: server.port, user: ""), prefer: nil, knownHosts: known, tunneled: true),
                               environment: SSHCommand.environment(askpass: nil), in: lab.folder)
        #expect(try await lost.finish() == 255)
        #expect(!server.wasReached)
    }
}
