import Foundation
import Observation

/// A program the user set up to run for a connection.
public struct ExternalTool: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    /// What connections call it.
    public var name = ""
    /// An absolute path, from a file dialog. Placeholders don't work here.
    public var program = ""
    /// One template per argument. See `ToolValues`.
    public var arguments: [String] = []
    /// An absolute path, or empty for the home folder.
    public var workingFolder = ""
    public var waitsForExit = false

    public init() {}

    /// Checks everything that doesn't depend on what is on the disk right now.
    public func validate() throws {
        guard Self.nameOK(name) else {
            throw ToolError("Give the tool a name of up to 100 letters, digits, spaces and - _ . + ( ) & #. It can't start with a dash or a dot.")
        }
        guard Self.pathOK(program) else { throw ToolError("Choose the program that \(name) runs.") }
        guard !Self.isShell(program) else {
            throw ToolError("\(name) can't be a shell, because a connection's name could then run commands. Choose the script or program itself.")
        }
        guard workingFolder.isEmpty || Self.pathOK(workingFolder) else { throw ToolError("Choose the working folder of \(name) again.") }
        guard arguments.count <= 100, arguments.allSatisfy({ $0.utf8.count <= 4000 }) else { throw ToolError("\(name) has too many or too long arguments.") }
        for template in arguments { try ToolValues.check(template) }
    }

    /// The same rule as the core's for the tool names in a connection.
    static func nameOK(_ name: String) -> Bool {
        (1...100).contains(name.unicodeScalars.count) && name.trimmingCharacters(in: .whitespacesAndNewlines) == name
            && !name.hasPrefix("-") && !name.hasPrefix(".")
            && name.unicodeScalars.allSatisfy { $0.properties.isAlphabetic || $0.properties.numericType != nil || " -_.+()&#".unicodeScalars.contains($0) }
    }

    private static func pathOK(_ path: String) -> Bool {
        path.hasPrefix("/") && path != "/" && path.utf8.count < 1024 && !hasControl(path)
    }

    /// `sh -c "ping {name}"` would let a connection's name run commands.
    static func isShell(_ path: String) -> Bool {
        // Also programs that take code as an argument, with or without a version ("python3.13").
        let shells: Set = ["sh", "bash", "zsh", "dash", "ksh", "csh", "tcsh", "fish", "env", "xargs", "osascript", "python", "pythonw", "perl", "ruby", "node", "php",
                           "tclsh", "expect", "awk", "gawk", "swift", "lua", "pwsh", "busybox"]
        let url = URL(filePath: path)
        return [url, url.resolvingSymlinksInPath()].contains {
            let name = $0.lastPathComponent.lowercased()
            return shells.contains(name) || shells.contains(String(name.prefix { !$0.isNumber }).trimmingCharacters(in: CharacterSet(charactersIn: "-.")))
        }
    }

    fileprivate static func hasControl(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    /// The file to run now. An app stands for the program inside it.
    @discardableResult
    public func executable() throws -> URL {
        try validate()
        var url = URL(filePath: program)
        if url.pathExtension.lowercased() == "app" {
            guard let inside = Bundle(url: url)?.executableURL else { throw ToolError("\(name) can't run: \(program) isn't a working app.") }
            url = inside
        }
        guard !Self.isShell(url.path) else { throw ToolError("\(name) can't run: its program is a shell.") }
        var info = stat()
        guard stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, access(url.path, X_OK) == 0 else {
            throw ToolError("\(name) can't run: there is no program at \(program). Choose it again in Settings, Tools.")
        }
        // The group "staff" is every normal user of this Mac.
        guard info.st_mode & S_IWOTH == 0, info.st_mode & S_IWGRP == 0 || info.st_gid != 20 else {
            throw ToolError("\(name) can't run: any user of this Mac could change its program.")
        }
        return url
    }
}

public struct ToolError: LocalizedError, Equatable {
    public let message: String
    public var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

/// What placeholders in a tool's arguments stand for. There is none for the
/// password: every program on the Mac can read another one's arguments.
public struct ToolValues: Sendable {
    public static let placeholders = ["host", "port", "username", "domain", "name", "mac"]
    private let values: [String: String]

    /// - Parameter settings: the connection's effective settings.
    public init(_ item: Item, settings: [Field: String]) {
        values = ["host": item.host, "port": String(item.port), "username": settings[.username] ?? "", "domain": settings[.domain] ?? "",
                  "name": item.name, "mac": item.macAddress]
    }

    /// The arguments with the values filled in. Each template gives exactly one
    /// argument, whatever the value contains, and values aren't searched again.
    public func fill(_ templates: [String]) throws -> [String] {
        try templates.map { template in
            try Self.check(template)
            var out = ""
            for part in Self.parts(template) {
                switch part {
                case .text(let text): out += text
                case .placeholder(let name):
                    let value = values[name] ?? ""
                    guard !ExternalTool.hasControl(value) else { throw ToolError("This connection's \(Self.title(name)) contains characters that can't be passed to a tool.") }
                    out += value
                }
            }
            // Otherwise a connection could switch on any option of the program.
            guard !out.hasPrefix("-") || template.hasPrefix("-") else {
                throw ToolError("The argument “\(template)” would start with a dash for this connection, so the program could take it for an option.")
            }
            return out
        }
    }

    static func check(_ template: String) throws {
        guard !ExternalTool.hasControl(template) else { throw ToolError("An argument contains invalid characters.") }
        let parts = parts(template)
        for case .placeholder(let name) in parts where !placeholders.contains(name) {
            throw ToolError(name.lowercased() == "password"
                ? "There is no {password}: other programs on this Mac could read it from the tool's arguments."
                : "There is no placeholder {\(name)}. You can use \(placeholders.map { "{\($0)}" }.joined(separator: " ")).")
        }
        if parts.count > 1, case .text(let start) = parts[0], start.allSatisfy({ $0 == "-" }) {
            throw ToolError("A placeholder can't come right after the dash in “\(template)”: the connection would then choose the option.")
        }
    }

    private enum Part { case text(String), placeholder(String) }

    private static func parts(_ template: String) -> [Part] {
        var parts: [Part] = [], rest = template[...]
        while let match = rest.firstMatch(of: /\{([A-Za-z_]+)\}/) {
            if match.range.lowerBound > rest.startIndex { parts.append(.text(String(rest[..<match.range.lowerBound]))) }
            parts.append(.placeholder(String(match.1)))
            rest = rest[match.range.upperBound...]
        }
        return rest.isEmpty ? parts : parts + [.text(String(rest))]
    }

    private static func title(_ placeholder: String) -> String { placeholder == "mac" ? "MAC address" : placeholder }
}

/// A running tool. It is started directly with a list of arguments, never by a shell.
public final class ToolProcess: Sendable {
    private let process: Process
    /// The exit code, or 128 plus the signal that ended it.
    public let exit: Task<Int32, Never>

    public init(_ tool: ExternalTool, values: ToolValues) throws {
        let process = Process()
        process.executableURL = try tool.executable()
        process.arguments = try values.fill(tool.arguments)
        process.environment = Self.environment
        let folder = tool.workingFolder.isEmpty ? URL.homeDirectory : URL(filePath: tool.workingFolder)
        guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
            throw ToolError("\(tool.name) can't run: its working folder doesn't exist.")
        }
        process.currentDirectoryURL = folder
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let (codes, report) = AsyncStream<Int32>.makeStream()
        process.terminationHandler = {
            report.yield($0.terminationReason == .uncaughtSignal ? 128 + $0.terminationStatus : $0.terminationStatus)
            report.finish()
        }
        do { try process.run() } catch { throw ToolError("\(tool.name) couldn't be started: \(error.localizedDescription)") }
        self.process = process
        exit = Task.detached {
            for await code in codes { return code }
            return -1
        }
    }

    /// Asks it to end, and makes it end if it hasn't after a few seconds.
    public func stop() {
        guard process.isRunning else { return }
        process.terminate()
        Task.detached { [process] in
            try? await Task.sleep(for: .seconds(3))
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    /// Only what most programs need, so nothing private in the app's own reaches them.
    static var environment: [String: String] {
        let own = ProcessInfo.processInfo.environment
        var env = ["LANG": "en_US.UTF-8", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin"]
        for name in ["HOME", "USER", "LOGNAME", "TMPDIR"] { env[name] = own[name] }
        return env
    }
}

/// The user's tools, in a file of their own. Imports and connection files can name
/// a tool but never define one.
@MainActor @Observable
public final class ToolStore {
    public private(set) var tools: [ExternalTool] = []
    /// Why the file isn't used. Nothing runs and nothing is saved until this is solved.
    public private(set) var problem: String?
    public let path: String

    private struct Contents: Codable { var format = 1, tools: [ExternalTool] }

    public init(path: String) {
        self.path = path
        load()
    }

    public func named(_ name: String) -> ExternalTool? { tools.first { $0.name == name } }

    private func load() {
        do { tools = try Self.read(path); problem = nil } catch {
            tools = []
            problem = userMessage(error)
        }
    }

    public func save(_ new: [ExternalTool]) throws {
        if let problem { throw ToolError(problem) }
        try Self.check(new)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try Self.write(encoder.encode(Contents(tools: new)), to: path)
        tools = new
    }

    /// Keeps the unusable file under another name and starts with no tools.
    public func setAside() throws {
        guard problem != nil else { return }
        guard rename(path, "\(path).damaged-\(Int(Date.now.timeIntervalSince1970))") == 0 else { throw POSIXError.last }
        load()
    }

    private static func check(_ tools: [ExternalTool]) throws {
        guard tools.count <= 200 else { throw ToolError("There are too many tools.") }
        for tool in tools { try tool.validate() }
        guard Set(tools.map { $0.name.lowercased() }).count == tools.count else { throw ToolError("Two tools have the same name.") }
        guard Set(tools.map(\.id)).count == tools.count else { throw ToolError("Two tools have the same identifier.") }
    }

    private static func read(_ path: String) throws -> [ExternalTool] {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return [] }
        guard fd >= 0 else { throw ToolError("The list of external tools can't be opened: \(POSIXError.last.localizedDescription)") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
            throw ToolError("The list of external tools isn't used, because other users could have changed it.")
        }
        let damaged = ToolError("The list of external tools is damaged, so no tool runs.")
        guard info.st_size <= 2_000_000, let data = try file.readToEnd() else { throw damaged }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? NSDictionary else { throw damaged }
        if let format = json["format"] as? Int, format > 1 { throw ToolError("The list of external tools was made by a newer version of Fairlead.") }
        // Anything that wouldn't be written back the same way isn't ours.
        guard let contents = try? JSONDecoder().decode(Contents.self, from: data), contents.format == 1,
              let again = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(contents)) as? NSDictionary, again == json,
              (try? check(contents.tools)) != nil else { throw damaged }
        return contents.tools
    }

    /// Replaces the file in one step, readable only by this user from the start.
    private static func write(_ data: Data, to path: String) throws {
        let folder = URL(filePath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temporary = folder.appending(path: ".external-tools-\(UUID())").path
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError.last }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try file.write(contentsOf: data)
            try file.synchronize()
            try file.close()
            guard rename(temporary, path) == 0 else { throw POSIXError.last }
        } catch {
            unlink(temporary)
            throw error
        }
    }
}

/// The tools a connection names.
public struct ToolNames: Equatable, Sendable {
    public let before: String, after: String, main: String

    /// - Parameter settings: from `Library.effective`, where unreviewed imports are off.
    public init(_ settings: [Field: String]) {
        before = settings[.toolBefore] ?? ""; after = settings[.toolAfter] ?? ""; main = settings[.toolMain] ?? ""
    }

    public var isEmpty: Bool { before.isEmpty && after.isEmpty && main.isEmpty }
}

/// Runs tools around sessions: before connecting, instead of it, and afterwards.
@MainActor @Observable
public final class ToolRunner {
    /// What keeps a connection from opening.
    public enum Gate: Equatable, Sendable { case running(tool: String), failed(String) }
    public enum Outcome: Equatable, Sendable {
        case connect
        /// A tool was started instead of a session.
        case replaced
        /// See the gate, or nothing if it was cancelled.
        case stopped
    }

    private struct Job { let tool: ExternalTool, values: ToolValues, place: ActivityEvent.Place }

    public let store: ToolStore
    private let log: ActivityLog
    private var gates: [String: Gate] = [:]
    /// Tells a cancelled or repeated try from the current one.
    @ObservationIgnored private var tries: [String: UUID] = [:]
    @ObservationIgnored private var waitingFor: [String: ToolProcess] = [:]
    @ObservationIgnored private var passes: Set<String> = []
    @ObservationIgnored private var after: [String: Job] = [:]
    @ObservationIgnored private var finishing: [String: ToolProcess] = [:]

    public init(store: ToolStore, log: ActivityLog) { self.store = store; self.log = log }

    public func gate(_ id: String) -> Gate? { gates[id] }
    public func isBusy(_ id: String) -> Bool { tries[id] != nil }

    /// Reserves the connection for `prepare`, in place of any earlier try.
    public func begin(_ id: String, waitingFor tool: String? = nil) -> UUID {
        cancel(id)
        let current = UUID()
        tries[id] = current
        gates[id] = tool.map { .running(tool: $0) }
        return current
    }

    /// Does everything that has to happen before the connection opens.
    public func prepare(_ item: Item, settings: [Field: String], current: UUID) async -> Outcome {
        let id = item.id, names = ToolNames(settings), values = ToolValues(item, settings: settings), place = ActivityEvent.Place(item)
        guard tries[id] == current else { return .stopped }
        func stop(_ message: String) -> Outcome {
            tries[id] = nil
            gates[id] = .failed(message)
            return .stopped
        }
        func job(_ name: String) throws -> Job? {
            if name.isEmpty { return nil }
            if let problem = store.problem { throw ToolError("\(item.name) uses the external tool “\(name)”. \(problem) See Settings, Tools.") }
            guard let tool = store.named(name) else {
                log.add(.toolUnknown(place))
                throw ToolError("\(item.name) uses the external tool “\(name)”, which isn't set up on this Mac. Add it in Settings, Tools, or choose another one under Edit, More.")
            }
            return Job(tool: tool, values: values, place: place)
        }

        do {
            // All of them first, so that nothing runs if the connection can't be opened as set up.
            let before = try job(names.before), main = try job(names.main), last = try job(names.after)

            // A reconnect: the tool after the old session comes before the one for the new.
            finish(id)
            if let old = finishing[id] {
                gates[id] = .running(tool: "the tool from the last session")
                waitingFor[id] = old
                _ = await old.exit.value
                guard tries[id] == current else { return .stopped }
            }
            if let before {
                let process = try start(before)
                if before.tool.waitsForExit {
                    gates[id] = .running(tool: before.tool.name)
                    waitingFor[id] = process
                    let code = await process.exit.value
                    guard tries[id] == current else { return .stopped }
                    guard code == 0 else { return stop("\(before.tool.name) has to run first, but it failed with code \(code). No connection was made.") }
                }
            }
            waitingFor[id] = nil
            tries[id] = nil
            gates[id] = nil
            guard let main else {
                after[id] = last
                passes.insert(id)
                return .connect
            }
            do {
                let process = try start(main)
                Task {
                    _ = await process.exit.value
                    if let last { _ = try? start(last) }
                }
            } catch {
                if let last { _ = try? start(last) }
                return stop(userMessage(error))
            }
            return .replaced
        } catch { return stop(userMessage(error)) }
    }

    /// Whether `prepare` just cleared this connection to open. True once.
    public func takePass(_ id: String) -> Bool { passes.remove(id) != nil }

    /// Stops waiting, and ends the tool it was waiting for.
    public func cancel(_ id: String) {
        tries[id] = nil
        gates[id] = nil
        passes.remove(id)
        waitingFor.removeValue(forKey: id)?.stop()
    }

    /// The session ended or was closed: runs its "after" tool, once.
    public func finish(_ id: String) {
        guard let job = after.removeValue(forKey: id), let process = try? start(job), job.tool.waitsForExit else { return }
        finishing[id] = process
        Task {
            _ = await process.exit.value
            if finishing[id] === process { finishing[id] = nil }
        }
    }

    /// For when the app quits. The tools go on without it.
    public func finishAll() {
        for id in Array(tries.keys) { cancel(id) }
        for id in Array(after.keys) { finish(id) }
    }

    /// Runs a tool because the user asked for it.
    public func run(_ tool: ExternalTool, for item: Item, settings: [Field: String]) throws {
        try start(Job(tool: tool, values: ToolValues(item, settings: settings), place: ActivityEvent.Place(item)))
    }

    @discardableResult
    private func start(_ job: Job) throws -> ToolProcess {
        let label = ActivityEvent.ToolLabel(job.tool)
        do {
            let process = try ToolProcess(job.tool, values: job.values)
            log.add(.toolStarted(label, job.place))
            Task {
                let code = await process.exit.value
                if code != 0 { log.add(.toolFailed(label, job.place, code: code)) }
            }
            return process
        } catch {
            log.add(.toolNotStarted(label, job.place))
            throw error
        }
    }
}
