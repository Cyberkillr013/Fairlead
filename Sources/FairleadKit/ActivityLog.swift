import Foundation
import Observation

/// Something that happened, for the activity log.
///
/// There is no case for free text, so a password can't be logged by accident. What
/// can be logged about a connection is what `Place` and `ToolLabel` keep of it.
public enum ActivityEvent: Sendable {
    /// A connection's name and address. Never the username: people type passwords there.
    public struct Place: Sendable {
        fileprivate let text: String

        public init(_ item: Item) {
            let host = item.host.contains(":") ? "[\(item.host)]" : item.host
            let address = item.port == item.kind.defaultPort ? item.host : "\(host):\(item.port)"
            let name = cleanForLog(item.name, limit: 80), shown = cleanForLog(address, limit: 120)
            text = item.isFolder || name == shown ? name : "\(name) (\(shown))"
        }
    }

    /// An external tool's name, without its arguments.
    public struct ToolLabel: Sendable {
        fileprivate let text: String
        public init(_ tool: ExternalTool) { text = cleanForLog(tool.name, limit: 80) }
    }

    /// Of a certificate. Keeps nothing but hexadecimal digits.
    public struct Fingerprint: Sendable, Equatable {
        fileprivate let text: String
        public init(_ sha256: String) {
            text = String(sha256.uppercased().filter { $0.isHexDigit && $0.isASCII }.prefix(64))
        }
    }

    public enum Level: Int, Comparable, CaseIterable, Sendable {
        case info, warning, error
        public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    case connecting(Place), connected(Place), connectionFailed(Place)
    /// `lost` means that nobody asked for it.
    case disconnected(Place, lost: Bool)
    case hostKeyTrusted(Place, HostKey, remembered: Bool), hostKeyDeclined(Place), hostKeyForgotten(Place)
    /// The server showed this key instead of the trusted one.
    case hostKeyChanged(Place, HostKey)
    case certificateTrusted(Place, Fingerprint, remembered: Bool), certificateDeclined(Place), certificateForgotten(Place)
    case certificateChanged(Place, Fingerprint)
    case backedUp, backupFailed, restored, restoreFailed
    case imported(connections: Int, passwordsRefused: Int)
    case toolStarted(ToolLabel, Place), toolFailed(ToolLabel, Place, code: Int32), toolNotStarted(ToolLabel, Place)
    /// The connection names a tool that isn't set up here.
    case toolUnknown(Place)
    case woken(Place)
    /// How many, never which: file names say a lot.
    case filesReceived(Place, count: Int), filesSent(Place, count: Int), filesFailed(Place), filesDeleted(Place, count: Int)
    /// A change that was refused, such as an invalid host name.
    case changeRefused

    public var level: Level {
        switch self {
        case .connecting, .connected, .hostKeyTrusted, .hostKeyForgotten, .certificateTrusted, .certificateForgotten, .backedUp, .restored, .toolStarted, .woken,
             .filesReceived, .filesSent, .filesDeleted: .info
        case .disconnected(_, let lost): lost ? .warning : .info
        case .imported(_, let refused): refused > 0 ? .warning : .info
        case .hostKeyDeclined, .certificateDeclined, .changeRefused, .filesFailed: .warning
        case .connectionFailed, .hostKeyChanged, .certificateChanged, .backupFailed, .restoreFailed, .toolFailed, .toolNotStarted, .toolUnknown: .error
        }
    }

    public var text: String {
        switch self {
        case .connecting(let place): "Connecting to \(place.text)"
        case .connected(let place): "Connected to \(place.text)"
        case .connectionFailed(let place): "Couldn't connect to \(place.text)"
        case .disconnected(let place, let lost): lost ? "Lost the connection to \(place.text)" : "Disconnected from \(place.text)"
        case .hostKeyTrusted(let place, let key, let remembered):
            "Trusted the host key of \(place.text)\(remembered ? "" : " for this session only"): \(Self.show(key))"
        case .hostKeyDeclined(let place): "Didn't trust the host key of \(place.text)"
        case .hostKeyForgotten(let place): "Forgot the host key of \(place.text)"
        case .hostKeyChanged(let place, let key): "Blocked \(place.text): its host key has changed to \(Self.show(key))"
        case .certificateTrusted(let place, let print, let remembered):
            "Trusted the certificate of \(place.text)\(remembered ? "" : " for this session only"): SHA-256 \(print.text)"
        case .certificateDeclined(let place): "Didn't trust the certificate of \(place.text)"
        case .certificateForgotten(let place): "Forgot the certificate of \(place.text)"
        case .certificateChanged(let place, let print): "Blocked \(place.text): its certificate has changed to SHA-256 \(print.text)"
        case .backedUp: "Backed up the connections"
        case .backupFailed: "A backup failed"
        case .restored: "Restored the connections from a backup"
        case .restoreFailed: "Couldn't restore a backup"
        case .imported(let count, let refused):
            "Imported \(count) item\(count == 1 ? "" : "s")" + (refused > 0 ? ". The Keychain refused \(refused) password\(refused == 1 ? "" : "s")" : "")
        case .toolStarted(let tool, let place): "Started \(tool.text) for \(place.text)"
        case .toolFailed(let tool, let place, let code): "\(tool.text) failed for \(place.text) with code \(code)"
        case .toolNotStarted(let tool, let place): "Couldn't start \(tool.text) for \(place.text)"
        case .toolUnknown(let place): "\(place.text) uses an external tool that isn't set up"
        case .filesReceived(let place, let count): "Copied \(count) file\(count == 1 ? "" : "s") from \(place.text)"
        case .filesSent(let place, let count): "Copied \(count) file\(count == 1 ? "" : "s") to \(place.text)"
        case .filesFailed(let place): "Copying files with \(place.text) didn't finish"
        case .filesDeleted(let place, let count): "Deleted \(count) item\(count == 1 ? "" : "s") on \(place.text)"
        case .woken(let place): "Sent a wake-up packet to \(place.text)"
        case .changeRefused: "A change wasn't possible"
        }
    }

    /// The server chooses both of these.
    private static func show(_ key: HostKey) -> String {
        "\(cleanForLog(key.algorithm, limit: 40)) \(cleanForLog(key.fingerprint, limit: 80))"
    }
}

/// One line without control characters or characters that reorder or hide text, of
/// at most `limit` scalars. (A single Character can be endlessly long.)
func cleanForLog(_ text: String, limit: Int) -> String {
    var out = String.UnicodeScalarView()
    for scalar in text.unicodeScalars {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned: continue
        default: break
        }
        if out.count == limit { return String(out) + "…" }
        out.append(scalar)
    }
    return String(out)
}

/// The latest events, in memory, and in a file if the user wants one.
@MainActor @Observable
public final class ActivityLog {
    public struct Entry: Identifiable, Sendable {
        public let id: Int, date: Date, level: ActivityEvent.Level, text: String

        public var line: String { "\(date.ISO8601Format()) \(level.label.uppercased()) \(text)" }
    }

    public private(set) var entries: [Entry] = []
    /// Why the log file can't be written, if it can't.
    public private(set) var fileProblem: String?
    public let file: LogFile
    private let limit: Int
    private let writesFile: @MainActor () -> Bool
    private var next = 0

    public init(file: LogFile, limit: Int = 1000, writesFile: @escaping @MainActor () -> Bool = { Setting.writesLogFile.value }) {
        self.file = file; self.limit = limit; self.writesFile = writesFile
    }

    public func add(_ event: ActivityEvent) {
        let entry = Entry(id: next, date: .now, level: event.level, text: event.text)
        next += 1
        entries.append(entry)
        if entries.count > limit { entries.removeFirst(entries.count - limit) }
        guard writesFile() else { return }
        do { try file.append(entry.line); fileProblem = nil } catch { fileProblem = "The log file couldn't be written: \(userMessage(error))" }
    }

    public func clear() { entries = [] }

    public func entries(from level: ActivityEvent.Level) -> [Entry] { entries.filter { $0.level >= level } }
}

extension ActivityEvent.Level {
    public var label: String {
        switch self { case .info: "Info"; case .warning: "Warning"; case .error: "Error" }
    }
}

/// A log file only this user can read. When it is full it becomes the one old file.
public struct LogFile: Sendable {
    public let path: String
    public var oldPath: String { path + ".old" }
    let limit: Int

    public init(path: String, limit: Int = 1_000_000) { self.path = path; self.limit = limit }

    func append(_ line: String) throws {
        let data = Data((line + "\n").utf8)
        var file = try open()
        if file.size > 0, file.size + data.count > limit {
            try file.handle.close()
            guard rename(path, oldPath) == 0 else { throw POSIXError.last }
            file = try open()
        }
        try file.handle.write(contentsOf: data)
        try file.handle.close()
    }

    /// Never follows a link, so the log can't be pointed at another file.
    private func open() throws -> (handle: FileHandle, size: Int) {
        let fd = Foundation.open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError.last }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw POSIXError.last }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1 else { throw POSIXError(.EPERM) }
        guard fchmod(fd, 0o600) == 0 else { throw POSIXError.last }
        return (handle, Int(info.st_size))
    }

    public var exists: Bool { [path, oldPath].contains(where: FileManager.default.fileExists) }

    public func delete() throws {
        for path in [path, oldPath] where unlink(path) != 0 && errno != ENOENT { throw POSIXError.last }
    }
}

extension POSIXError {
    static var last: POSIXError { POSIXError(.init(rawValue: errno) ?? .EIO) }
}
