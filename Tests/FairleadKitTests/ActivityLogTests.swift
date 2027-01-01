import Foundation
import Testing
@testable import FairleadKit

private let secret = "Fake-Passw0rd-42"

private func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "fairlead-test-\(UUID())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func mode(_ path: String) throws -> Int {
    try #require(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
}

@MainActor @Suite struct ActivityLogTests {
    private func events(_ item: Item, _ key: HostKey, _ tool: ExternalTool) -> [ActivityEvent] {
        let place = ActivityEvent.Place(item), label = ActivityEvent.ToolLabel(tool)
        return [
            .connecting(place), .connected(place), .connectionFailed(place), .disconnected(place, lost: true), .disconnected(place, lost: false),
            .hostKeyTrusted(place, key, remembered: true), .hostKeyTrusted(place, key, remembered: false), .hostKeyDeclined(place),
            .hostKeyForgotten(place), .hostKeyChanged(place, key), .backedUp, .backupFailed, .restored, .restoreFailed,
            .imported(connections: 2, passwordsRefused: 1), .toolStarted(label, place), .toolFailed(label, place, code: 3),
            .toolNotStarted(label, place), .toolUnknown(place), .woken(place), .changeRefused,
        ]
    }

    /// Everything about a connection where a password could end up, except its name and address.
    @Test func nothingButNamesAndAddressesIsLogged() throws {
        var item = Item(new: .ssh, name: "web", host: "web.example", own: [
            .username: "me:\(secret)", .domain: secret, .userField: secret, .openingCommand: "login \(secret)", .sshOptions: secret, .tags: secret,
        ])
        item.notes = secret
        item.macAddress = secret
        var tool = ExternalTool()
        tool.name = "Tool"; tool.program = "/opt/\(secret)"; tool.arguments = ["--password=\(secret)"]; tool.workingFolder = "/\(secret)"
        let key = HostKey(algorithm: "ssh-ed25519", key: secret, fingerprint: "SHA256:x", sinceMs: nil)
        let path = try temporaryFolder().appending(path: "activity.log").path
        let log = ActivityLog(file: LogFile(path: path), writesFile: { true })
        for event in events(item, key, tool) { log.add(event) }
        #expect(log.entries.count == 21)
        #expect(log.fileProblem == nil)
        #expect(!log.entries.contains { $0.line.contains(secret) })
        let file = try String(contentsOfFile: path, encoding: .utf8)
        #expect(!file.contains(secret))
        #expect(file.contains("ERROR Couldn't connect to web (web.example)"))
    }

    @Test func hostileTextIsCleanedAndShortened() {
        let item = Item(new: .ssh, name: "a\u{202E}b\n2026 ERROR fake\u{1B}[31m\u{200B}\u{2028}" + String(repeating: "x", count: 5000), host: "a.example")
        let key = HostKey(algorithm: "ssh\r\n\u{2066}" + String(repeating: "\u{301}", count: 5000), key: "", fingerprint: "SHA\u{0}" + String(repeating: "y", count: 5000), sinceMs: nil)
        for event in events(item, key, ExternalTool()) {
            let bad = event.text.unicodeScalars.filter { [.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) }
            #expect(bad.isEmpty)
            #expect(event.text.unicodeScalars.count < 500)
        }
        #expect(cleanForLog("a\u{202E}b\nc", limit: 10) == "abc")
        #expect(cleanForLog("abcdef", limit: 3) == "abc…")
    }

    @Test func memoryIsLimitedAndFiltered() throws {
        let log = ActivityLog(file: LogFile(path: "/nonexistent/x"), limit: 10, writesFile: { false })
        for _ in 0..<30 { log.add(.backedUp) }
        log.add(.backupFailed)
        #expect(log.entries.count == 10)
        #expect(Set(log.entries.map(\.id)).count == 10)
        #expect(log.entries(from: .error).count == 1)
        #expect(log.entries(from: .info).count == 10)
        log.clear()
        #expect(log.entries.isEmpty)
    }

    @Test func fileIsOffByDefaultAndItsProblemsAreShown() throws {
        #expect(!Setting.writesLogFile.standard)
        let path = try temporaryFolder().appending(path: "activity.log").path
        ActivityLog(file: LogFile(path: path), writesFile: { false }).add(.backedUp)
        #expect(!FileManager.default.fileExists(atPath: path))
        let broken = ActivityLog(file: LogFile(path: "/nonexistent/activity.log"), writesFile: { true })
        broken.add(.backedUp)
        #expect(broken.fileProblem != nil)
        #expect(broken.entries.count == 1)
    }

    @Test func filePermissionsAndRotation() throws {
        let path = try temporaryFolder().appending(path: "activity.log").path
        FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o644])
        let file = LogFile(path: path, limit: 100)
        for i in 0..<50 { try file.append("line \(i) \(String(repeating: "z", count: 30))") }
        for each in [path, file.oldPath] {
            #expect(try mode(each) == 0o600)
            #expect(try Data(contentsOf: URL(filePath: each)).count <= 100)
        }
        #expect(try String(contentsOfFile: path, encoding: .utf8).contains("line 49"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: URL(filePath: path).deletingLastPathComponent().path).count == 2, "one old file only")
        try file.delete()
        #expect(!file.exists)
        try file.delete()
    }

    @Test func fileIsNeverALink() throws {
        let folder = try temporaryFolder(), target = folder.appending(path: "target"), path = folder.appending(path: "activity.log").path
        try Data("keep".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target.path)
        #expect(throws: POSIXError.self) { try LogFile(path: path).append("x") }
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.linkItem(atPath: target.path, toPath: path)
        #expect(throws: POSIXError.self) { try LogFile(path: path).append("x") }
        #expect(try Data(contentsOf: target) == Data("keep".utf8))
    }
}
