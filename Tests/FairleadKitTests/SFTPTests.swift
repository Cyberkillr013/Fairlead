import Foundation
import Synchronization
import Testing
@testable import FairleadKit

/// Files over SFTP: with the server that comes with macOS, and with one that misbehaves.
@Suite(.timeLimit(.minutes(1))) struct SFTPTests {
    /// Folders on "the server" and on "this Mac", and a connection between them.
    private final class Lab: Sendable {
        let root = FileManager.default.temporaryDirectory.appending(path: "fairlead-sftp-\(UUID())"), process = Process(), client: SFTPClient
        let ended = Mutex(0)
        var there: URL { root.appending(path: "there") }
        var here: URL { root.appending(path: "here") }
        var folder: RemotePath { RemotePath(there.path) }

        init(trick: String? = nil) async throws {
            for name in ["there", "here"] { try FileManager.default.createDirectory(at: root.appending(path: name), withIntermediateDirectories: true) }
            let ours = try Self.start(process, trick, root)
            let box = Weak()
            client = try await SFTPClient(ours) { box.lab.withLock { $0.value?.ended.withLock { $0 += 1 } } }
            box.lab.withLock { $0.value = self }
        }
        /// Returns our end. Theirs is closed here, or nobody would notice when the server goes away.
        private static func start(_ process: Process, _ trick: String?, _ root: URL) throws -> ByteChannel {
            let (ours, their) = try ByteChannel.pair(), theirs = their.descriptor
            defer { withExtendedLifetime(their) {} }
            process.executableURL = URL(filePath: trick == nil ? "/usr/libexec/sftp-server" : "/usr/bin/python3")
            process.arguments = trick.map { ["-I", URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "FakeServers/sftp.py").path, $0] } ?? ["-d", root.appending(path: "there").path]
            let input = FileHandle(fileDescriptor: dup(theirs), closeOnDealloc: true), output = FileHandle(fileDescriptor: dup(theirs), closeOnDealloc: true)
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            try input.close()
            try output.close()
            return ours
        }
        private final class Weak: Sendable {
            struct Reference { weak var value: Lab? }
            let lab = Mutex(Reference())
        }
        deinit { client.close(); process.terminate(); try? FileManager.default.removeItem(at: root) }
    }

    private func files(in folder: URL) throws -> [String: Data] {
        let folder = folder.resolvingSymlinksInPath()
        var found: [String: Data] = [:]
        for case let url as URL in try #require(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey])) {
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                found[String(url.resolvingSymlinksInPath().path.dropFirst(folder.path.count + 1)).precomposedStringWithCanonicalMapping] = try Data(contentsOf: url)
            }
        }
        return found
    }

    @Test func foldersGoThereAndBack() async throws {
        let lab = try await Lab(), manager = FileManager.default
        let source = lab.here.appending(path: "source"), inner = source.appending(path: "a folder/deep")
        try manager.createDirectory(at: inner, withIntermediateDirectories: true)
        let large = Data((0..<3_000_017).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761 >> 7) })
        let contents: [String: Data] = ["large.bin": large, "empty": Data(), "exactly": large.prefix(SFTPClient.chunk), "a folder/deep/ünï çode 🙂.txt": Data("x".utf8)]
        for (name, data) in contents { try data.write(to: source.appending(path: name)) }
        try manager.createSymbolicLink(at: source.appending(path: "link"), withDestinationURL: URL(filePath: "/etc/hosts"))

        let sent = ByteCounter()
        let up = try await FileCopy(lab.client) { sent.add($0) }.upload([source], to: lab.folder, replacing: false)
        #expect(up == .init(files: 4, skipped: 1), "links aren't followed")
        #expect(sent.total == contents.values.reduce(0) { $0 + $1.count })
        #expect(try files(in: lab.there.appending(path: "source")) == contents)

        let list = try await lab.client.list(lab.folder)
        #expect(list.map(\.name.text) == ["source"] && list[0].kind == .folder)
        try manager.createSymbolicLink(at: lab.there.appending(path: "source/link"), withDestinationURL: URL(filePath: "/etc/hosts"))
        let back = lab.here.appending(path: "back")
        try manager.createDirectory(at: back, withIntermediateDirectories: false)
        let down = try await FileCopy(lab.client) { _ in }.download(list, in: lab.folder, to: back)
        #expect(down == .init(files: 4, skipped: 1))
        #expect(try files(in: back.appending(path: "source")) == contents)
        #expect(try back.appending(path: "source/large.bin").resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil, "macOS knows that it was downloaded")
    }

    @Test func nothingIsReplacedUnasked() async throws {
        let lab = try await Lab(), copy = FileCopy(lab.client) { _ in }
        let mine = lab.here.appending(path: "note.txt"), theirs = lab.there.appending(path: "note.txt")
        try Data("mine".utf8).write(to: mine)
        try Data("theirs, longer".utf8).write(to: theirs)
        #expect(try await copy.upload([mine], to: lab.folder, replacing: false) == .init(files: 0, skipped: 1))
        #expect(try Data(contentsOf: theirs) == Data("theirs, longer".utf8))
        let list = try await lab.client.list(lab.folder)
        _ = try await copy.download(list, in: lab.folder, to: lab.here)
        #expect(try Data(contentsOf: mine) == Data("mine".utf8))
        #expect(try Data(contentsOf: lab.here.appending(path: "note 2.txt")) == Data("theirs, longer".utf8))
        #expect(try await copy.upload([mine], to: lab.folder, replacing: true).files == 1)
        #expect(try Data(contentsOf: theirs) == Data("mine".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: lab.here.path).sorted() == ["note 2.txt", "note.txt"], "no parts left over")
    }

    @Test func changes() async throws {
        let lab = try await Lab(), path = { (name: String) in lab.folder.appending(RemotePath(name)) }
        #expect(try await lab.client.realPath(RemotePath(".")).text.hasSuffix("/there"))
        try await lab.client.makeFolder(path("one"))
        try Data("x".utf8).write(to: lab.there.appending(path: "one/file"))
        let outside = lab.here.appending(path: "keep")
        try Data("x".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: lab.there.appending(path: "one/link"), withDestinationURL: lab.here)
        try await lab.client.rename(path("one"), to: path("two"))
        #expect(try await lab.client.look(at: path("two")).kind == .folder)
        #expect(try await lab.client.look(at: path("two/link"), followingLinks: false).kind == .link)
        try await lab.client.delete(path("two"), .folder)
        #expect(try await lab.client.list(lab.folder).isEmpty)
        #expect(FileManager.default.fileExists(atPath: outside.path), "a link goes, what it points to stays")
        await #expect { try await lab.client.look(at: path("gone")) } throws: { ($0 as? SFTPProblem)?.kind == .notFound }
        await #expect { try await lab.client.makeFolder(RemotePath("/fairlead-test")) } throws: { [.notAllowed, .refused].contains(($0 as? SFTPProblem)?.kind) }
    }

    @Test func theServerCannotWriteOutsideTheChosenFolder() async throws {
        let lab = try await Lab(trick: "names"), place = lab.here.appending(path: "chosen")
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: false)
        let list = try await lab.client.list(RemotePath("/home"))
        #expect(list.count == 5, "without ..")
        #expect(!list.contains { $0.name.text.contains("\n") || $0.name.text.contains("\u{1B}") })
        let result = try await FileCopy(lab.client) { _ in }.download(list, in: RemotePath("/home"), to: place)
        #expect(result == .init(files: 3, skipped: 2))
        #expect(try FileManager.default.contentsOfDirectory(atPath: lab.here.path) == ["chosen"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: lab.root.path).sorted() == ["here", "there"])
        #expect(try Data(contentsOf: place.appending(path: "good.txt")) == Data("0123456789".utf8), "one byte at a time")
        await #expect(throws: SFTPProblem.damaged) { try await lab.client.delete(RemotePath("/home"), .folder) }
    }

    @Test(arguments: ["endless", "huge", "short", "stranger"]) func nonsenseEndsIt(_ trick: String) async throws {
        let lab = try await Lab(trick: trick)
        await #expect(throws: SFTPProblem.self) { try await lab.client.list(RemotePath("/home")) }
    }

    @Test func aServerWithoutSFTPIsNoticed() async throws { await #expect(throws: SFTPProblem.self) { try await Lab(trick: "banner") } }

    @Test func anEndIsReportedOnceAndOnlyIfNobodyAskedForIt() async throws {
        let lost = try await Lab(), closed = try await Lab()
        kill(lost.process.processIdentifier, SIGKILL)
        lost.process.waitUntilExit()
        await #expect(throws: SFTPProblem.closed) { try await lost.client.list(lost.folder) }
        closed.client.close()
        await #expect(throws: SFTPProblem.closed) { try await closed.client.list(closed.folder) }
        closed.process.waitUntilExit()
        try await Task.sleep(for: .milliseconds(100))
        #expect(lost.ended.withLock { $0 } == 1)
        #expect(closed.ended.withLock { $0 } == 0)
    }

    @Test func aStoppedDownloadLeavesNothingBehind() async throws {
        let lab = try await Lab()
        try Data(count: 60_000_000).write(to: lab.there.appending(path: "big"))
        let list = try await lab.client.list(lab.folder), got = ByteCounter()
        let work = Task { try await FileCopy(lab.client) { got.add($0) }.download(list, in: lab.folder, to: lab.here) }
        while got.total == 0 { await Task.yield() }
        work.cancel()
        _ = await work.result
        #expect(try FileManager.default.contentsOfDirectory(atPath: lab.here.path).isEmpty)
        #expect(try await lab.client.list(lab.folder).count == 1, "the connection still works")
    }

    /// The way the app does it: ssh signs in and carries the files.
    @MainActor @Test func filesComeThroughSSH() async throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folder = try PrivateFolder(), key = folder.path + "/key", keygen = Process(), server = Process(), output = Pipe(), input = Pipe()
        keygen.executableURL = URL(filePath: "/usr/bin/ssh-keygen")
        keygen.arguments = ["-q", "-t", "ed25519", "-N", "", "-C", "fake", "-f", key]
        try keygen.run()
        keygen.waitUntilExit()
        try FileManager.default.createDirectory(atPath: folder.path + "/there", withIntermediateDirectories: false)
        _ = try folder.write("hello", to: "there/file")
        server.executableURL = root.appending(path: "Tests/FakeSSHServer/target/debug/fake-ssh-server")
        server.arguments = [key, "Fake-Passw0rd", "jump", folder.path + "/there"]
        server.standardInput = input
        server.standardOutput = output
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate() }
        var first = Data()
        while let byte = try output.fileHandleForReading.read(upToCount: 1), byte != Data("\n".utf8) { first += byte }
        let port = try #require(UInt16(String(decoding: first, as: UTF8.self))), keys = try HostKeyStore.open(path: folder.path + "/keys.json")
        let shown = try #require(parsePresentedKey(knownHosts: "x " + String(contentsOfFile: key + ".pub", encoding: .utf8)))
        try keys.trust(host: "127.0.0.1", port: port, key: shown)

        let helper = Bundle.allBundles.map { $0.bundleURL.deletingLastPathComponent().appending(path: "fairlead-askpass").path }.first(where: FileManager.default.isExecutableFile) ?? root.path + "/.build/debug/fairlead-askpass"
        let hop = SSHHop(id: "a", name: "a", target: SSHTarget(host: "127.0.0.1", port: port, user: "tester"), savedPassword: { "Fake-Passw0rd" })
        let tunnel = SSHTunnel(toFilesOf: [hop], keys: keys, helper: helper)
        #expect(tunnel.isAtDestination)
        tunnel.open()
        while tunnel.state == .opening { try await Task.sleep(for: .milliseconds(10)) }
        guard case .open(.files(let channel)) = tunnel.state else { Issue.record("\(tunnel.state)"); return }
        let client = try await SFTPClient(channel) {}
        #expect(try await client.list(client.realPath(RemotePath("."))).map(\.name.text) == ["file"])
        client.close()
        tunnel.close()
    }

    @Test func paths() {
        #expect(RemotePath("/a/b").parent == RemotePath("/a") && RemotePath("/a").parent == RemotePath("/") && RemotePath("/").parent == RemotePath("/"))
        #expect(RemotePath("/").appending(RemotePath("a")) == RemotePath("/a"))
        for bad in ["", ".", "..", "a/b", "/", "a\0b"] { #expect(RemotePath(bad).localName == nil) }
        #expect(RemotePath("..a").localName == "..a")
    }
}
