import Foundation
import Testing
@testable import FairleadKit

private func tool(_ name: String, _ program: String, _ arguments: [String] = [], waits: Bool = false) -> ExternalTool {
    var tool = ExternalTool()
    tool.name = name; tool.program = program; tool.arguments = arguments; tool.waitsForExit = waits
    return tool
}

private func item(_ name: String = "web", user: String = "tester") -> (Item, [Field: String]) {
    var item = Item(new: .ssh, name: name, host: "web.example")
    item.id = "a"
    item.macAddress = "00:11:22:aa:bb:cc"
    return (item, [.username: user, .domain: "CORP"])
}

private func values(_ name: String = "web", user: String = "tester") -> ToolValues { let i = item(name, user: user); return ToolValues(i.0, settings: i.1) }

@MainActor private struct Fixture {
    let folder = FileManager.default.temporaryDirectory.appending(path: "fairlead-test-\(UUID())")
    let store: ToolStore, runner: ToolRunner, log: ActivityLog
    var file: URL { folder.appending(path: "external-tools.json") }

    init(_ tools: [ExternalTool] = []) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        store = ToolStore(path: folder.appending(path: "external-tools.json").path)
        log = ActivityLog(file: LogFile(path: folder.appending(path: "activity.log").path), writesFile: { false })
        runner = ToolRunner(store: store, log: log)
        try store.save(tools)
    }

    /// A program that writes its arguments, one per line, and its environment.
    func recorder(exit code: Int = 0) throws -> (program: String, output: URL) {
        let script = folder.appending(path: "record \(code)"), output = folder.appending(path: "out-\(code)")
        try """
        #!/bin/sh
        for a in "$@"; do printf '<%s>\\n' "$a"; done >> "\(output.path)"
        /usr/bin/env > "\(output.path).env"
        exit \(code)
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return (script.path, output)
    }

    func prepare(_ fields: [Field: String]) async -> ToolRunner.Outcome {
        let (item, settings) = item()
        return await runner.prepare(item, settings: settings.merging(fields) { $1 }, current: runner.begin(item.id))
    }

    func made(_ name: String) -> Bool { FileManager.default.fileExists(atPath: folder.appending(path: name).path) }
    func touch(_ name: String, waits: Bool = false) -> ExternalTool { tool(name, "/usr/bin/touch", [folder.appending(path: name).path], waits: waits) }

    func wait(_ done: () -> Bool) async -> Bool {
        for _ in 0..<100 where !done() { try? await Task.sleep(for: .milliseconds(50)) }
        return done()
    }
}

@Suite struct ToolArgumentTests {
    @Test func placeholders() throws {
        let filled = try values().fill(["-p{port}", "{username}@{host}", "{domain}\\{username}", "{name}", "{mac}", "{ \"json\": {} }", "$HOME"])
        #expect(filled == ["-p22", "tester@web.example", "CORP\\tester", "web", "00:11:22:aa:bb:cc", "{ \"json\": {} }", "$HOME"])
    }

    @Test(arguments: ["two words", "\"quoted\" 'text'", "$(touch /tmp/x)", "`id`; id | id && id > x", "{host}{username}", "a\\", "*", "ü 🚀"])
    func hostileValuesStayOneArgument(_ name: String) throws {
        #expect(try values(name).fill(["{name}", "n={name}!"]) == [name, "n=\(name)!"])
    }

    @Test(arguments: ["a\nb", "a\u{0}b", "a\rb", "a\u{1B}[0m"]) func controlCharactersAreRefused(_ name: String) {
        #expect(throws: ToolError.self) { try values(name).fill(["{name}"]) }
    }

    @Test func valuesCantBecomeOptions() throws {
        #expect(throws: ToolError.self) { try values("-rf").fill(["{name}"]) }
        #expect(throws: ToolError.self) { try values("--output=/x").fill(["{name}"]) }
        #expect(throws: ToolError.self) { try values(user: "").fill(["{username}-x"]) }
        #expect(throws: ToolError.self) { try values("-rf").fill(["-{name}"]) }
        #expect(throws: ToolError.self) { try values().fill(["--{name}"]) }
        #expect(try values("-rf").fill(["-n{name}", "--name={name}", "./{name}"]) == ["-n-rf", "--name=-rf", "./-rf"])
    }

    @Test func thereIsNoPassword() {
        for template in ["{password}", "x{PASSWORD}", "{Password}", "{nothing}"] { #expect(throws: ToolError.self) { try values().fill([template]) } }
        #expect(!ToolValues.placeholders.contains("password"))
    }

    @Test(arguments: [("", "/usr/bin/true"), ("-x", "/usr/bin/true"), (" x", "/usr/bin/true"), ("a/b", "/usr/bin/true"), ("a\u{202E}b", "/usr/bin/true"),
                      ("a", ""), ("a", "true"), ("a", "../true"), ("a", "/usr/bin/true\n"), ("a", "/bin/sh"), ("a", "/bin/zsh"), ("a", "/usr/bin/env")])
    func badToolsAreRefused(_ name: String, _ program: String) {
        #expect(throws: ToolError.self) { try tool(name, program).validate() }
    }

    @Test func programIsCheckedBeforeEachStart() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "fairlead-test-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(throws: ToolError.self) { try tool("a", folder.appending(path: "missing").path).executable() }
        #expect(throws: ToolError.self) { try tool("a", folder.path).executable() }
        let shell = folder.appending(path: "innocent").path
        try FileManager.default.createSymbolicLink(atPath: shell, withDestinationPath: "/bin/bash")
        #expect(throws: ToolError.self) { try tool("a", shell).executable() }
        let open = folder.appending(path: "open").path
        FileManager.default.createFile(atPath: open, contents: Data("#!/usr/bin/true\n".utf8))
        #expect(throws: ToolError.self) { try tool("a", open).executable() }
        #expect(chmod(open, 0o777) == 0)
        #expect(throws: ToolError.self) { try tool("a", open).executable() }
        #expect(chmod(open, 0o755) == 0)
        #expect(try tool("a", open).executable().path == open)
    }
}

@MainActor @Suite struct ToolStoreTests {
    @Test func savedPrivatelyAndReadBack() throws {
        let f = try Fixture([tool("Ping", "/sbin/ping", ["-c1", "{host}"], waits: true)])
        let mode = try FileManager.default.attributesOfItem(atPath: f.file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        let again = ToolStore(path: f.file.path)
        #expect(again.tools == f.store.tools && again.problem == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.folder.path) == ["external-tools.json"], "no temporary file is left")
    }

    @Test func duplicateNamesAreRefused() throws {
        let f = try Fixture([tool("Ping", "/sbin/ping")])
        #expect(throws: ToolError.self) { try f.store.save(f.store.tools + [tool("ping", "/usr/bin/true")]) }
        #expect(f.store.tools.count == 1)
    }

    @Test(arguments: [("}", ""), ("/sbin/ping", "/bin/sh"), ("/sbin/ping", "ping"), ("{host}", "{password}"), ("\"format\" : 1", "\"format\" : 1, \"x\" : 2"),
                      ("\"name\"", "\"extra\" : true, \"name\""), ("\"format\" : 1", "\"format\" : 9"), ("\"waitsForExit\" : false,", "")])
    func damagedFileRunsNothingAndIsKept(_ old: String, _ new: String) throws {
        let f = try Fixture([tool("Ping", "/sbin/ping", ["{host}"])])
        let good = try String(contentsOf: f.file, encoding: .utf8)
        #expect(good.contains(old))
        let bad = good.replacing(old, with: new)
        try bad.write(to: f.file, atomically: true, encoding: .utf8)
        let store = ToolStore(path: f.file.path)
        #expect(store.tools.isEmpty && store.problem != nil)
        #expect(throws: ToolError.self) { try store.save([]) }
        #expect(try String(contentsOf: f.file, encoding: .utf8) == bad)
        try store.setAside()
        #expect(store.problem == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.folder.path).contains { $0.contains("damaged") })
        try store.save([tool("New", "/usr/bin/true")])
    }

    @Test func fileOthersCouldChangeIsRefused() throws {
        let f = try Fixture([tool("Ping", "/sbin/ping")])
        #expect(chmod(f.file.path, 0o666) == 0)
        #expect(ToolStore(path: f.file.path).problem != nil)
        #expect(chmod(f.file.path, 0o600) == 0)
        let link = f.folder.appending(path: "link.json").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: f.file.path)
        #expect(ToolStore(path: link).problem != nil)
        #expect(ToolStore(path: f.file.path).problem == nil)
    }
}

@MainActor @Suite struct ToolRunnerTests {
    @Test func realProgramGetsExactArgumentsAndLittleEnvironment() async throws {
        let f = try Fixture(), hostile = "a b \"c\" $(touch x) 'd' *; id"
        let (program, output) = try f.recorder()
        setenv("FAIRLEAD_TEST_PRIVATE", "Fake-Passw0rd", 1)
        let process = try ToolProcess(tool("Record", program, ["{name}", "--n={name}", "", "last"]), values: values(hostile))
        #expect(await process.exit.value == 0)
        #expect(try String(contentsOf: output, encoding: .utf8) == "<\(hostile)>\n<--n=\(hostile)>\n<>\n<last>\n")
        let names = Set(try String(contentsOfFile: output.path + ".env", encoding: .utf8).split(separator: "\n").map { $0.prefix { $0 != "=" } })
        #expect(names.isSubset(of: ["LANG", "PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "PWD", "SHLVL", "_", "OLDPWD", "__CF_USER_TEXT_ENCODING"]), "\(names)")
    }

    @Test func failingToolStopsTheConnection() async throws {
        let f = try Fixture()
        try f.store.save([tool("Fails", "/usr/bin/false", waits: true), f.touch("after"), f.touch("main")])
        #expect(await f.prepare([.toolBefore: "Fails", .toolAfter: "after", .toolMain: "main"]) == .stopped)
        guard case .failed(let message) = f.runner.gate("a") else { Issue.record("no message"); return }
        #expect(message.contains("Fails") && message.contains("code 1"))
        #expect(!f.runner.takePass("a") && !f.runner.isBusy("a"))
        f.runner.finish("a")
        #expect(!f.made("after") && !f.made("main"))
        #expect(await f.wait { f.log.entries(from: .error).count == 1 })
    }

    @Test func aFailureIsNotWaitedForUnlessAsked() async throws {
        let f = try Fixture([tool("Fails", "/usr/bin/false")])
        #expect(await f.prepare([.toolBefore: "Fails"]) == .connect)
        #expect(f.runner.takePass("a") && !f.runner.takePass("a"), "one pass, for one connection")
    }

    @Test func beforeThenConnectThenAfterOnce() async throws {
        let f = try Fixture()
        try f.store.save([f.touch("before", waits: true), f.touch("after")])
        #expect(await f.prepare([.toolBefore: "before", .toolAfter: "after"]) == .connect)
        #expect(f.made("before") && !f.made("after"))
        f.runner.finish("a")
        #expect(await f.wait { f.made("after") })
        let started = f.log.entries.count
        f.runner.finish("a")
        #expect(f.log.entries.count == started)
    }

    @Test func toolInsteadOfTheSession() async throws {
        let f = try Fixture()
        try f.store.save([f.touch("main"), f.touch("after")])
        #expect(await f.prepare([.toolMain: "main", .toolAfter: "after"]) == .replaced)
        #expect(!f.runner.takePass("a"))
        #expect(await f.wait { f.made("main") && f.made("after") })
    }

    @Test(arguments: [Field.toolBefore, .toolAfter, .toolMain]) func unknownToolStopsBeforeAnythingRuns(_ field: Field) async throws {
        let f = try Fixture()
        try f.store.save([f.touch("before", waits: true)])
        var fields = [Field.toolBefore: "before"]
        fields[field] = "Missing"
        #expect(await f.prepare(fields) == .stopped)
        guard case .failed(let message) = f.runner.gate("a") else { Issue.record("no message"); return }
        #expect(message.contains("“Missing”"))
        #expect(!f.made("before"))
    }

    @Test func cancellingEndsTheTool() async throws {
        let f = try Fixture([tool("Slow", "/bin/sleep", ["30"], waits: true)])
        let (item, settings) = item()
        let current = f.runner.begin("a")
        let outcome = Task { await f.runner.prepare(item, settings: settings.merging([.toolBefore: "Slow"]) { $1 }, current: current) }
        #expect(await f.wait { f.runner.gate("a") == .running(tool: "Slow") })
        f.runner.cancel("a")
        #expect(await outcome.value == .stopped)
        #expect(f.runner.gate("a") == nil && !f.runner.takePass("a"))
    }

    /// The names come from `effective`, which leaves unreviewed imports out.
    @Test func unreviewedImportRunsNothing() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "fairlead-test-\(UUID())/connections.json")
        let library = try Library(path: folder.path, vault: KeychainVault(service: "local.fairlead.test-unused"))
        var new = Item(new: .ssh, name: "a", host: "a.example", own: [.toolBefore: "Evil", .toolAfter: "Evil", .toolMain: "Evil"])
        new.needsReview = true
        let id = try library.save(new)
        guard library[id]?.needsReview == true else { Issue.record("the core dropped the mark"); return }
        #expect(ToolNames(try library.effective(for: id)).isEmpty)
        try library.markReviewed(id, shown: library.pendingReview(for: id))
        #expect(ToolNames(try library.effective(for: id)).before == "Evil")
    }
}
