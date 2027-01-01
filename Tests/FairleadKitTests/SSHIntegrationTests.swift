import Foundation
import Synchronization
import Testing
@testable import FairleadKit

// Real ssh against servers on 127.0.0.1. All names, keys and passwords are fake.

private let secret = "Fake-Passw0rd-SSH-77"
private let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
private let fakeServer = root + "/Tests/FakeSSHServer/target/debug/fake-ssh-server"
private let helper = root + "/.build/debug/fairlead-askpass"

private struct Missing: Error, CustomStringConvertible { let description: String }

private func read(_ path: String) -> String { (try? Data(contentsOf: URL(filePath: path))).map { String(decoding: $0, as: UTF8.self) } ?? "" }

/// Waits for something, never longer than `seconds`.
private func eventually(_ seconds: Double = 8, _ done: () -> Bool) async -> Bool {
    let deadline = Date.now + seconds
    while !done() {
        if .now > deadline { return false }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return true
}

/// A program with its output in a file. Stopped when released.
private final class Running {
    let process = Process(), input = Pipe(), log: String
    var output: String { read(log) }
    var pid: pid_t { process.processIdentifier }

    init(_ program: String, _ arguments: [String], environment: [String: String]? = nil, in folder: PrivateFolder) throws {
        guard FileManager.default.isExecutableFile(atPath: program) else {
            throw Missing(description: "\(program) isn't built. Run ./Scripts/test.sh, which builds it.")
        }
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

    func finish(_ seconds: Double = 12) async throws -> Int32 {
        guard await eventually(seconds, { !process.isRunning }) else { throw Missing(description: "still running: \(output)") }
        return process.terminationStatus
    }

    func stop() {
        guard process.isRunning else { return }
        process.terminate()
        let deadline = Date.now + 2
        while process.isRunning, .now < deadline { usleep(5_000) }
        if process.isRunning { kill(pid, SIGKILL) }
    }
    deinit { stop() }
}

private func run(_ program: String, _ arguments: [String], in folder: PrivateFolder) async throws -> String {
    let running = try Running(program, arguments, in: folder)
    try running.input.fileHandleForWriting.close()
    let status = try await running.finish()
    guard status == 0 else { throw Missing(description: "\(program) failed: \(running.output)") }
    return running.output
}

/// Test files and keys, away from any session's own folder.
private struct Lab {
    let folder: PrivateFolder
    init() throws { folder = try PrivateFolder() }

    func makeKey(_ name: String, type: String = "ed25519", passphrase: String = "") async throws -> String {
        let path = folder.path + "/" + name
        _ = try await run("/usr/bin/ssh-keygen", ["-q", "-t", type, "-N", passphrase, "-C", "fake", "-f", path], in: folder)
        return path
    }

    func hostKey(_ path: String) throws -> HostKey { try #require(parsePresentedKey(knownHosts: "x " + read(path + ".pub"))) }

    func server(_ key: String, password: String = secret) async throws -> Server {
        let running = try Running(fakeServer, [key, password], in: folder)
        // The port is on the first line.
        guard await eventually(8, { running.output.contains("\n") }), let port = UInt16(running.output.prefix { $0 != "\n" }) else {
            throw Missing(description: "the fake server didn't start: \(running.output)")
        }
        return Server(running: running, port: port)
    }

    /// macOS's own sshd, for what the fake server can't do: other key types and
    /// signing in with a key. It only ever runs "echo".
    func systemServer(_ keys: [String], authorized: String = "none") async throws -> Server {
        // It can't pick a free port and tell, so try a few.
        for _ in 0..<5 {
            let port = UInt16.random(in: 20000...48000)
            let config = try folder.write("""
            ListenAddress 127.0.0.1
            Port \(port)
            \(keys.map { "HostKey \($0)" }.joined(separator: "\n"))
            AuthorizedKeysFile \(authorized)
            PidFile none
            LogLevel VERBOSE
            UsePAM no
            StrictModes no
            PasswordAuthentication no
            KbdInteractiveAuthentication no
            ForceCommand /bin/echo SIGNED-IN

            """, to: "sshd")
            let running = try Running("/usr/sbin/sshd", ["-D", "-e", "-f", config], in: folder)
            if await eventually(4, { running.output.contains("Server listening") || !running.process.isRunning }), running.process.isRunning {
                return Server(running: running, port: port)
            }
        }
        throw Missing(description: "sshd didn't start")
    }
}

private struct Server {
    let running: Running, port: UInt16
    /// The fake server's "<method> <user>" for each sign-in attempt.
    var attempts: [String] { running.output.split(separator: "\n").dropFirst().map(String.init) }
    func target(_ user: String = "alice") -> SSHTarget { SSHTarget(host: "127.0.0.1", port: port, user: user) }
}

/// One session, put together as the app does it.
private final class Session {
    struct Seen: Sendable { var questions: [SSHQuestion] = [], connected = 0, strangers = 0 }
    private final class Shared: Sendable {
        let seen = Mutex(Seen()), pid = Mutex<pid_t>(0)
    }
    private let shared = Shared()
    let folder: PrivateFolder, askpass: Askpass, ssh: Running
    var seen: Seen { shared.seen.withLock { $0 } }

    init(
        _ target: SSHTarget, pinned: String, key: HostKey, lab: Lab, extra: [String] = ["-F", "/dev/null"],
        answer: @escaping @Sendable (SSHQuestion) async -> String?
    ) throws {
        folder = try PrivateFolder()
        let known = try folder.write(pinned, to: "pinned")
        askpass = try Askpass(helper: helper, folder: folder) { [shared] request in
            while shared.pid.withLock({ $0 }) == 0 { try? await Task.sleep(for: .milliseconds(5)) }
            guard ProcessTree.isDescendant(request.pid, of: shared.pid.withLock { $0 }) else {
                shared.seen.withLock { $0.strangers += 1 }
                return nil
            }
            switch request.kind {
            case .connected:
                shared.seen.withLock { $0.connected += 1 }
                return nil
            case .question(let prompt):
                let question = SSHQuestion(prompt)
                shared.seen.withLock { $0.questions.append(question) }
                return await answer(question)
            }
        }
        var environment = SSHCommand.environment(askpass: askpass)
        environment["SSH_AUTH_SOCK"] = nil // Never offer the developer's own keys.
        ssh = try Running(SSHCommand.program, extra + SSHCommand.session(target, key: key, knownHosts: known), environment: environment, in: lab.folder)
        shared.pid.withLock { $0 = ssh.pid }
    }

    func connected() async -> Bool { await eventually { seen.connected > 0 || !ssh.process.isRunning } && seen.connected > 0 }
}

private let terminal = ["-tt", "-F", "/dev/null"]

@Suite(.serialized, .timeLimit(.minutes(1))) struct SSHIntegrationTests {
    // MARK: Looking at the host key

    @Test(arguments: ["ed25519", "ecdsa"]) func probeReturnsTheServersKey(type: String) async throws {
        let lab = try Lab(), path = try await lab.makeKey("host", type: type), server = try await type == "ecdsa" ? lab.systemServer([path]) : lab.server(path)
        let key = try await HostKeyProbe.run(server.target("secret-user"))
        #expect(try key == lab.hostKey(path))
        let listing = try await run("/usr/bin/ssh-keygen", ["-lf", path + ".pub"], in: lab.folder)
        #expect(listing.split(separator: " ").dropFirst().first.map(String.init) == key.fingerprint)

        // As the app decides about it.
        let store = try HostKeyStore.open(path: lab.folder.path + "/hosts.json")
        #expect(judgeHostKey(presented: key, trusted: store.lookup(host: "127.0.0.1", port: server.port)) == .unknown)
        try store.trust(host: "127.0.0.1", port: server.port, key: key)
        #expect(judgeHostKey(presented: key, trusted: store.lookup(host: "127.0.0.1", port: server.port)) == .trusted)
        let other = try lab.hostKey(await lab.makeKey("other"))
        guard case .changed = judgeHostKey(presented: other, trusted: store.lookup(host: "127.0.0.1", port: server.port)) else {
            Issue.record("another key must count as changed"); return
        }
    }

    /// Otherwise a server with several keys would look changed.
    @Test func probeAsksForTheTrustedKindOfKey() async throws {
        let lab = try Lab(), a = try await lab.makeKey("a"), b = try await lab.makeKey("b", type: "ecdsa"), c = try await lab.makeKey("c", type: "rsa")
        let server = try await lab.systemServer([a, b, c])
        for path in [a, b, c] {
            let trusted = try lab.hostKey(path)
            #expect(try await HostKeyProbe.run(server.target(), trusted: trusted) == trusted)
        }
    }

    @Test func probeTellsNoUsernameAndSignsInNowhere() async throws {
        let lab = try Lab(), server = try await lab.server(lab.makeKey("host"))
        _ = try await HostKeyProbe.run(server.target("secret-user"))
        // Let ssh finish by itself too, so the server sees all it would ever send.
        let seen = try lab.folder.write("", to: "seen")
        let ssh = try Running(SSHCommand.program, ["-F", "/dev/null"] + SSHCommand.probe(server.target("secret-user"), prefer: nil, knownHosts: seen),
                              environment: SSHCommand.environment(askpass: nil), in: lab.folder)
        #expect(try await ssh.finish() == 255)
        #expect(await eventually { server.attempts.contains("none fairlead") })
        #expect(Set(server.attempts) == ["none fairlead"])
    }

    /// Such a server used to hold the probe until its 25 second deadline.
    @Test func probeIsQuickWithAServerThatLetsAnyoneIn() async throws {
        let lab = try Lab(), path = try await lab.makeKey("host"), server = try await lab.server(path, password: "")
        let start = Date.now
        #expect(try await HostKeyProbe.run(server.target()) == lab.hostKey(path))
        #expect(Date.now.timeIntervalSince(start) < 8)
    }

    @Test func probeExplainsFailures() async throws {
        let lab = try Lab(), server = try await lab.server(lab.makeKey("host"))
        server.running.stop() // Its port is now closed.
        for (target, words) in [(server.target(), "refused"), (SSHTarget(host: "nowhere.invalid", port: 22, user: ""), "resolve")] {
            let start = Date.now
            do {
                _ = try await HostKeyProbe.run(target)
                Issue.record("there is no such server")
            } catch let error as ProbeError {
                #expect(error.message.contains(words), "\(error.message)")
            }
            #expect(Date.now.timeIntervalSince(start) < 20)
        }
    }

    // MARK: Host key checks by ssh itself

    @Test func trustedKeyConnectsAndPasswordStaysPrivate() async throws {
        let lab = try Lab(), path = try await lab.makeKey("host"), key = try lab.hostKey(path), server = try await lab.server(path)
        let session = try Session(server.target(), pinned: knownHostsFor(key: key), key: key, lab: lab, extra: terminal) {
            $0.isAccountPassword ? secret : nil
        }
        #expect(await session.connected(), "\(session.ssh.output)")
        #expect(await eventually { session.ssh.output.contains("FAKE SERVER READY") })
        #expect(session.seen.questions.count == 1)
        #expect(session.seen.strangers == 0)

        let everyone = try await run("/bin/ps", ["-axww", "-o", "args"], in: lab.folder)
        let own = everyone.split(separator: "\n").filter { !$0.contains("fake-ssh-server") } // It gets the password as an argument.
        #expect(own.contains { $0.contains("HostKeyAlias=fairlead-host") && $0.contains("-p \(server.port)") }, "ps must show the session")
        #expect(!own.contains { $0.contains(secret) })
        let environment = try await run("/bin/ps", ["-Eww", "-p", String(session.ssh.pid)], in: lab.folder)
        #expect(environment.contains("HostKeyAlias=fairlead-host"))
        #expect(!environment.contains(secret))
        // ps may hide the environment of Apple's programs, so look at what was passed too.
        #expect(session.ssh.process.environment?.values.contains { $0.contains(secret) } == false)

        let files = try FileManager.default.contentsOfDirectory(atPath: session.folder.path)
        #expect(Set(files) == ["pinned", "ask"])
        #expect(!read(session.folder.path + "/pinned").contains(secret))
        #expect(!session.ssh.output.contains(secret), "nor on the terminal")

        try session.ssh.input.fileHandleForWriting.write(contentsOf: Data("exit\r".utf8))
        #expect(try await session.ssh.finish() == 0)
    }

    enum Pin: CaseIterable { case changed, changedAlgorithm, empty }

    @Test(arguments: Pin.allCases) func wrongKeyIsRefusedBeforeAnyPassword(_ pin: Pin) async throws {
        let lab = try Lab(), first = try await lab.makeKey("first"), key = try lab.hostKey(first)
        let shown = switch pin {
        case .changed: try await lab.makeKey("second")
        case .changedAlgorithm: try await lab.makeKey("second", type: "ecdsa")
        case .empty: first
        }
        // It worked with the first key...
        do {
            let server = try await lab.server(first)
            let good = try Session(server.target(), pinned: knownHostsFor(key: key), key: key, lab: lab, extra: terminal) { _ in secret }
            #expect(await good.connected(), "\(good.ssh.output)")
        }
        // ...and must not with this one, even when the user's settings ask for less.
        let server = try await pin == .changedAlgorithm ? lab.systemServer([shown]) : lab.server(shown)
        let weak = "Host *\n  StrictHostKeyChecking no\n  NoHostAuthenticationForLocalhost yes\n  UserKnownHostsFile /dev/null\n"
        // Behind a proxy, newer versions of ssh can be told to skip the check altogether.
        let proxied = weak + "  NoHostAuthenticationForProxyCommand yes\n  ProxyCommand /usr/bin/nc %h %p\n"
        for (name, text) in [("lax", weak), ("proxied", proxied)] {
            let lax = try lab.folder.write(text, to: name)
            let bad = try Session(server.target(), pinned: pin == .empty ? "" : knownHostsFor(key: key), key: key, lab: lab, extra: ["-tt", "-F", lax]) { _ in secret }
            #expect(try await bad.ssh.finish() == 255)
            let reason = pin == .changedAlgorithm ? "no matching host key type found. Their offer: ecdsa" : "Host key verification failed"
            #expect(bad.ssh.output.contains(reason), "\(bad.ssh.output)")
            #expect(bad.seen.questions.isEmpty && bad.seen.connected == 0 && bad.seen.strangers == 0)
        }
        #expect(!server.running.output.contains("alice"), "the server never even learns the username")
    }

    @Test func hostileSettingsDoNotWin() async throws {
        let lab = try Lab()
        let config = try lab.folder.write("""
        Host *
          StrictHostKeyChecking no
          UserKnownHostsFile /x/evil
          GlobalKnownHostsFile /x/evil
          HostKeyAlias evil
          HostKeyAlgorithms ssh-rsa
          VerifyHostKeyDNS yes
          UpdateHostKeys yes
          ControlMaster auto
          ControlPath /x/evil-%C
          ForwardAgent yes
          ForwardX11 yes
          GatewayPorts yes
          NoHostAuthenticationForLocalhost yes
          PermitLocalCommand yes
          LocalCommand /x/evil
          KnownHostsCommand /x/evil
          User evil
          Port 666

        """, to: "config")
        let key = try lab.hostKey(await lab.makeKey("host"))
        let ours = SSHCommand.session(SSHTarget(host: "a.example", port: 2222, user: "alice"), key: key, knownHosts: "/x/pinned")
        func effective(_ arguments: [String]) async throws -> [String: String] {
            let lines = try await run(SSHCommand.program, ["-G", "-F", config] + arguments, in: lab.folder).split(separator: "\n")
            return Dictionary(lines.map { line in
                let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
                return (parts[0], parts.count > 1 ? parts[1] : "")
            }, uniquingKeysWith: { a, _ in a })
        }
        // The file is really read: without our options it does win.
        let plain = try await effective(["--", "a.example"])
        #expect(plain["hostkeyalias"] == "evil" && plain["controlpath"]?.contains("evil") == true && plain["knownhostscommand"] == "/x/evil")

        let settings = try await effective(ours)
        let expected = [
            "stricthostkeychecking": "true", "userknownhostsfile": "/x/pinned", "globalknownhostsfile": "/dev/null",
            "hostkeyalias": "fairlead-host", "hostkeyalgorithms": "ssh-ed25519", "verifyhostkeydns": "false", "updatehostkeys": "false",
            "controlmaster": "false", "forwardagent": "no", "forwardx11": "no", "gatewayports": "no", "permitlocalcommand": "yes",
            "localcommand": "exec \"$SSH_ASKPASS\" --connected", "user": "alice", "port": "2222", "hostname": "a.example",
        ]
        for (name, value) in expected { #expect(settings[name] == value, "\(name)") }
        // ssh leaves these out, or says "none", when they are off.
        for name in ["controlpath", "knownhostscommand"] { #expect(settings[name] ?? "none" == "none") }
        #expect(!settings.values.contains { $0.contains("evil") })
    }

    // MARK: Questions

    @Test func wrongPasswordIsAskedAgainAndFails() async throws {
        let lab = try Lab(), path = try await lab.makeKey("host"), key = try lab.hostKey(path), server = try await lab.server(path)
        let session = try Session(server.target(), pinned: knownHostsFor(key: key), key: key, lab: lab, extra: terminal) { _ in "wrong" }
        #expect(try await session.ssh.finish() == 255)
        #expect(session.seen.questions.count > 1)
        #expect(session.seen.questions.allSatisfy { $0.isAccountPassword })
        #expect(session.seen.connected == 0)
    }

    @Test func refusingToAnswerFails() async throws {
        let lab = try Lab(), path = try await lab.makeKey("host"), key = try lab.hostKey(path), server = try await lab.server(path)
        let session = try Session(server.target(), pinned: knownHostsFor(key: key), key: key, lab: lab, extra: terminal) { _ in nil }
        #expect(try await session.ssh.finish() == 255)
        #expect(!session.seen.questions.isEmpty && session.seen.connected == 0)
    }

    @Test func oneTimeCodeIsNotTheAccountPassword() async throws {
        let lab = try Lab(), path = try await lab.makeKey("host"), key = try lab.hostKey(path), server = try await lab.server(path)
        // What the user types is right here; the point is how the question is classed.
        let session = try Session(server.target("otp-alice"), pinned: knownHostsFor(key: key), key: key, lab: lab, extra: terminal) {
            $0.isAccountPassword ? nil : secret
        }
        #expect(await session.connected(), "\(session.ssh.output)")
        #expect(session.seen.questions.map(\.text) == ["(otp-alice@fairlead-host) One-time code:"])
        #expect(session.seen.questions.allSatisfy { !$0.isAccountPassword && $0.isSecret })
    }

    /// The jump host asks through the same helper, but the saved password isn't for it.
    @Test func jumpHostDoesNotGetTheAccountPassword() async throws {
        let lab = try Lab(), path = try await lab.makeKey("host"), key = try lab.hostKey(path), jump = try await lab.server(path)
        let known = try lab.folder.write("[127.0.0.1]:\(jump.port) \(key.algorithm) \(key.key)\n", to: "jump-hosts")
        let config = try lab.folder.write("""
        Host target.invalid
          ProxyJump jumper@127.0.0.1:\(jump.port)
        Host 127.0.0.1
          UserKnownHostsFile \(known)
          StrictHostKeyChecking yes

        """, to: "config")
        let session = try Session(SSHTarget(host: "target.invalid", port: 22, user: "alice"), pinned: knownHostsFor(key: key), key: key, lab: lab, extra: ["-tt", "-F", config]) {
            $0.isAccountPassword ? secret : nil
        }
        #expect(try await session.ssh.finish() == 255)
        #expect(session.seen.questions.contains { $0.text.contains("jumper@127.0.0.1") }, "\(session.ssh.output)")
        #expect(session.seen.questions.allSatisfy { !$0.isAccountPassword })
        #expect(session.seen.strangers == 0)
    }

    @Test func keyPassphraseIsAskedSeparately() async throws {
        let lab = try Lab(), path = try await lab.makeKey("host"), key = try lab.hostKey(path)
        let user = try await lab.makeKey("user", passphrase: "fake-phrase")
        let authorized = try lab.folder.write(read(user + ".pub"), to: "authorized")
        let server = try await lab.systemServer([path], authorized: authorized)
        let session = try Session(server.target(NSUserName()), pinned: knownHostsFor(key: key), key: key, lab: lab, extra: ["-F", "/dev/null", "-i", user, "-o", "IdentitiesOnly=yes"]) {
            $0.isAccountPassword ? nil : "fake-phrase"
        }
        #expect(await session.connected(), "\(session.ssh.output) \(server.running.output)")
        #expect(try await session.ssh.finish() == 0)
        #expect(session.ssh.output.contains("SIGNED-IN"))
        #expect(session.seen.questions.count == 1)
        #expect(session.seen.questions.first?.text.hasPrefix("Enter passphrase for key") == true)
        #expect(session.seen.questions.first?.isAccountPassword == false)
    }

    // MARK: The helper and its socket

    @Test func onlyTheHelperIsAnswered() async throws {
        let lab = try Lab(), folder = try PrivateFolder(), asked = Asked()
        let askpass = try Askpass(helper: helper, folder: folder) { request in
            asked.pids.withLock { $0.append(request.pid) }
            return secret
        }
        #expect(try permissions(askpass.socketPath) == 0o600)
        #expect(try permissions(folder.path) == 0o700)

        // Another program at the socket.
        let stranger = try Running("/usr/bin/nc", ["-U", askpass.socketPath], in: lab.folder)
        try stranger.input.fileHandleForWriting.write(contentsOf: Data("Qpassword?".utf8))
        try stranger.input.fileHandleForWriting.close()
        _ = try await stranger.finish()
        #expect(stranger.output.isEmpty)
        // The same program from another place.
        let copy = lab.folder.path + "/fairlead-askpass"
        try FileManager.default.copyItem(atPath: helper, toPath: copy)
        let environment = SSHCommand.environment(askpass: askpass)
        let copied = try Running(copy, ["password?"], environment: environment, in: lab.folder)
        #expect(try await copied.finish() == 1)
        #expect(copied.output.isEmpty)
        #expect(asked.pids.withLock { $0.isEmpty })

        // The real one, to show that the socket works.
        let real = try Running(helper, ["password?"], environment: environment, in: lab.folder)
        #expect(try await real.finish() == 0)
        #expect(real.output == secret + "\n")
        #expect(asked.pids.withLock { $0 } == [real.pid])
    }

    private final class Asked: Sendable { let pids = Mutex<[pid_t]>([]) }

    /// The app's terminal starts ssh with fork, which passes on every open file that isn't marked.
    @Test func anotherSessionStartedMeanwhileDoesNotHoldUpTheAnswer() async throws {
        let lab = try Lab(), folder = try PrivateFolder()
        var pid: pid_t = 0
        defer { if pid > 0 { kill(pid, SIGKILL); waitpid(pid, nil, 0) } }
        let asked = Asked(), gate = Gate()
        let askpass = try Askpass(helper: helper, folder: folder) { request in
            asked.pids.withLock { $0.append(request.pid) }
            await gate.wait()
            return secret
        }
        let question = try Running(helper, ["password?"], environment: SSHCommand.environment(askpass: askpass), in: lab.folder)
        #expect(await eventually { asked.pids.withLock { !$0.isEmpty } })
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("20"), nil]
        defer { arguments.forEach { free($0) } }
        #expect(posix_spawn(&pid, "/bin/sleep", nil, nil, &arguments, nil) == 0)
        gate.open()
        #expect(try await question.finish(5) == 0)
        #expect(question.output == secret + "\n")
    }

    private final class Gate: Sendable {
        private let isOpen = Mutex(false)
        func open() { isOpen.withLock { $0 = true } }
        func wait() async { while !isOpen.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(5)) } }
    }

    @Test func folderIsGoneAfterRelease() async throws {
        var folder: PrivateFolder? = try PrivateFolder()
        var askpass: Askpass? = try Askpass(helper: helper, folder: #require(folder)) { _ in nil }
        let path = try #require(folder?.path)
        folder = nil
        #expect(askpass != nil && FileManager.default.fileExists(atPath: path + "/ask"), "kept while in use")
        askpass = nil
        #expect(await eventually(2) { !FileManager.default.fileExists(atPath: path) })
    }

    @Test func processTreeTellsFamilyFromStrangers() throws {
        let lab = try Lab()
        let a = try Running("/bin/sleep", ["20"], in: lab.folder), b = try Running("/bin/sleep", ["20"], in: lab.folder)
        #expect(ProcessTree.isDescendant(a.pid, of: getpid()))
        #expect(!ProcessTree.isDescendant(a.pid, of: b.pid))
        #expect(!ProcessTree.isDescendant(getpid(), of: a.pid), "not the other way round")
        #expect(!ProcessTree.isDescendant(a.pid, of: a.pid))
        #expect(!ProcessTree.isDescendant(1, of: a.pid))
        // Everything comes from process 1, so that proves nothing.
        for ancestor: pid_t in [-1, 0, 1] { #expect(!ProcessTree.isDescendant(a.pid, of: ancestor)) }
        let gone = a.pid
        a.stop()
        #expect(!ProcessTree.isDescendant(gone, of: getpid()))
    }
}
