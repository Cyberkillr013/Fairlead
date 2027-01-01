import Foundation
import Synchronization

/// Both directions of a connection to another program, such as ssh. Closed when released.
public final class ByteChannel: Sendable, Equatable {
    let descriptor: Int32
    init(_ descriptor: Int32) {
        self.descriptor = descriptor
        // A session started later must not inherit it, and writing to an ended one is an error, not a signal.
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }
    /// A pair of connected ends.
    static func pair() throws -> (ours: ByteChannel, theirs: ByteChannel) {
        var ends: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { throw POSIXError.last }
        return (ByteChannel(ends[0]), ByteChannel(ends[1]))
    }
    /// Wakes up whoever reads or writes.
    func shut() { shutdown(descriptor, SHUT_RDWR) }
    deinit { close(descriptor) }
    public static func == (a: ByteChannel, b: ByteChannel) -> Bool { a === b }
}

/// A file name or path as the server has it, which can be any bytes.
public struct RemotePath: Hashable, Sendable {
    let bytes: Data
    init(_ bytes: Data) { self.bytes = bytes }
    public init(_ text: String) { bytes = Data(text.utf8) }

    /// Safe to show: nothing invisible in it.
    public var text: String { cleanForLog(String(decoding: bytes, as: UTF8.self), limit: 4096) }

    /// `name` in this folder.
    public func appending(_ name: RemotePath) -> RemotePath {
        RemotePath(bytes.last == UInt8(ascii: "/") ? bytes + name.bytes : bytes + Data("/".utf8) + name.bytes)
    }

    /// The folder this is in. The top folder is in itself.
    public var parent: RemotePath {
        guard let slash = bytes.lastIndex(of: UInt8(ascii: "/")) else { return self }
        return RemotePath(slash == bytes.startIndex ? Data("/".utf8) : Data(bytes[..<slash]))
    }

    /// A name to use on this Mac, or `nil` if it would lead somewhere else. The server
    /// chooses it, and "../../.zshrc" must not end up in the home folder.
    public var localName: String? {
        let name = String(decoding: bytes, as: UTF8.self)
        guard !name.isEmpty, name != ".", name != "..", name.utf8.count <= 255, !name.contains(where: { $0 == "/" || $0 == "\0" }), !name.utf8.contains(0), !name.utf8.contains(UInt8(ascii: "/")) else { return nil }
        return name
    }
}

public struct RemoteFile: Hashable, Sendable, Identifiable {
    public enum Kind: Sendable { case file, folder, link, other }
    public let name: RemotePath, kind: Kind, size: UInt64?, modified: Date?
    /// Such as 0o644.
    public let permissions: UInt32?
    public var id: RemotePath { name }

    /// Like "rw-r--r--".
    public var permissionText: String {
        guard let permissions else { return "" }
        return (0..<9).map { bit in permissions & (0o400 >> bit) != 0 ? ["r", "w", "x"][bit % 3] : "-" }.joined()
    }
}

public struct SFTPProblem: LocalizedError, Equatable, Sendable {
    public enum Kind: Sendable { case notFound, notAllowed, refused, closed, damaged, local }
    public let kind: Kind, message: String
    public var errorDescription: String? { message }
    static let closed = SFTPProblem(kind: .closed, message: "The server closed the connection.")
    static let damaged = SFTPProblem(kind: .damaged, message: "The server sent something that isn't valid SFTP.")
}

/// Files on a server over SFTP version 3, which practically every SSH server speaks.
/// The connection itself belongs to ssh.
public final class SFTPClient: Sendable {
    struct Packet { let type: UInt8, body: Data }

    private struct State {
        var next: UInt32 = 0
        var waiting: [UInt32: CheckedContinuation<Packet, any Error>] = [:]
        var hello: CheckedContinuation<Void, any Error>?
        var isOpen = true
    }

    private let channel: ByteChannel, state = Mutex(State()), writer = DispatchQueue(label: "fairlead.sftp.write")
    private let onEnd: @Sendable () -> Void
    /// What one request reads or writes. Every server takes this much.
    static let chunk = 32_768
    /// Requests on the way at a time, so that a slow network doesn't mean slow files.
    static let window = 32
    static let maxPacket = 1 << 20
    static let maxFiles = 200_000

    /// - Parameter onEnd: called once, on another thread, if the connection ends before `close`.
    public init(_ channel: ByteChannel, onEnd: @escaping @Sendable () -> Void) async throws {
        self.channel = channel; self.onEnd = onEnd
        try await withCheckedThrowingContinuation { hello in
            state.withLock { $0.hello = hello }
            Thread.detachNewThread { [self] in read() }
            write(Self.frame(1, Self.int(3)))
        }
    }

    /// `onEnd` isn't called after this.
    public func close() { end(.closed, quietly: true) }
    deinit { channel.shut() }

    // MARK: Packets

    private static func int(_ n: UInt32) -> Data { withUnsafeBytes(of: n.bigEndian) { Data($0) } }
    private static func long(_ n: UInt64) -> Data { withUnsafeBytes(of: n.bigEndian) { Data($0) } }
    private static func string(_ bytes: Data) -> Data { int(UInt32(bytes.count)) + bytes }
    private static func frame(_ type: UInt8, _ body: Data) -> Data { int(UInt32(body.count + 1)) + [type] + body }

    private func write(_ data: Data) {
        writer.async { [channel] in
            data.withUnsafeBytes { bytes in
                var sent = 0
                while sent < bytes.count {
                    let n = Darwin.write(channel.descriptor, bytes.baseAddress! + sent, bytes.count - sent)
                    if n < 0, errno == EINTR { continue }
                    if n <= 0 { return channel.shut() }
                    sent += n
                }
            }
        }
    }

    private func readExactly(_ count: Int) -> Data? {
        var data = Data(count: count), got = 0
        while got < count {
            let n = data.withUnsafeMutableBytes { Darwin.read(channel.descriptor, $0.baseAddress! + got, count - got) }
            if n < 0, errno == EINTR { continue }
            if n <= 0 { return nil }
            got += n
        }
        return data
    }

    private func read() {
        while true {
            guard let head = readExactly(4) else { return end(.closed) }
            let size = head.reduce(0) { $0 << 8 | Int($1) }
            guard (1...Self.maxPacket).contains(size) else { return end(.damaged) }
            guard let packet = readExactly(size) else { return end(.closed) }
            var parser = Parser(packet)
            guard let type = try? parser.byte() else { return end(.damaged) }
            if let hello = state.withLock({ state in defer { state.hello = nil }; return state.hello }) {
                guard type == 2, let version = try? parser.int(), version >= 3 else {
                    hello.resume(throwing: SFTPProblem.damaged)
                    return end(.damaged, quietly: true)
                }
                hello.resume()
                continue
            }
            // An answer to nothing means that both sides have lost track.
            guard let id = try? parser.int(), let waiting = state.withLock({ $0.waiting.removeValue(forKey: id) }) else { return end(.damaged) }
            waiting.resume(returning: Packet(type: type, body: parser.rest))
        }
    }

    private func end(_ problem: SFTPProblem, quietly: Bool = false) {
        let (waiting, hello, wasOpen) = state.withLock { state in
            defer { state.waiting = [:]; state.hello = nil; state.isOpen = false }
            return (state.waiting.values, state.hello, state.isOpen)
        }
        channel.shut()
        hello?.resume(throwing: problem)
        waiting.forEach { $0.resume(throwing: problem) }
        if wasOpen, !quietly, hello == nil { onEnd() }
    }

    private func ask(_ type: UInt8, _ body: Data) async throws -> Packet {
        try await withCheckedThrowingContinuation { reply in
            let id: UInt32? = state.withLock { state in
                guard state.isOpen else { return nil }
                state.next &+= 1
                state.waiting[state.next] = reply
                return state.next
            }
            guard let id else { return reply.resume(throwing: SFTPProblem.closed) }
            write(Self.frame(type, Self.int(id) + body))
        }
    }

    /// For requests that are answered with a status.
    private func order(_ type: UInt8, _ body: Data) async throws {
        let answer = try await ask(type, body)
        if let problem = try Self.problem(answer) { throw problem }
    }

    /// The status in a packet, or `nil` for success. Throws `notStatus` for anything else.
    private static func problem(_ packet: Packet) throws -> SFTPProblem? {
        guard packet.type == 101 else { throw SFTPProblem.damaged }
        var parser = Parser(packet.body)
        let code = try parser.int()
        // Old servers leave the text out.
        let said = (try? parser.string()).map { cleanForLog(String(decoding: $0, as: UTF8.self), limit: 200) } ?? ""
        return switch code {
        case 0: nil
        case 2: SFTPProblem(kind: .notFound, message: "It doesn't exist on the server any more.")
        case 3: SFTPProblem(kind: .notAllowed, message: "The server doesn't allow this.")
        case 6, 7: .closed
        case 8: SFTPProblem(kind: .refused, message: "The server doesn't support this.")
        default: SFTPProblem(kind: .refused, message: said.isEmpty || said == "Failure" ? "The server couldn't do this." : "The server couldn't do this: \(said)")
        }
    }

    private static func isEnd(_ packet: Packet) -> Bool { packet.type == 101 && packet.body.prefix(4) == int(1) }

    /// Reads what the server sent without ever going past the end.
    struct Parser {
        private var data: Data
        init(_ data: Data) { self.data = data }
        var rest: Data { Data(data) }

        private mutating func take(_ count: Int) throws -> Data {
            guard count >= 0, count <= data.count else { throw SFTPProblem.damaged }
            defer { data = data.dropFirst(count) }
            return data.prefix(count)
        }
        mutating func byte() throws -> UInt8 { try take(1).first! }
        mutating func int() throws -> UInt32 { try take(4).reduce(0) { $0 << 8 | UInt32($1) } }
        mutating func long() throws -> UInt64 { try take(8).reduce(0) { $0 << 8 | UInt64($1) } }
        mutating func string() throws -> Data { Data(try take(Int(int()))) }

        mutating func file(_ name: RemotePath) throws -> RemoteFile {
            let flags = try int()
            let size = flags & 1 != 0 ? try long() : nil
            if flags & 2 != 0 { _ = try long() } // owner and group, as numbers
            let mode = flags & 4 != 0 ? try int() : nil
            var modified: Date?
            if flags & 8 != 0 {
                _ = try int()
                modified = Date(timeIntervalSince1970: Double(try int()))
            }
            if flags & 0x8000_0000 != 0 {
                let count = try int()
                guard count <= 1000 else { throw SFTPProblem.damaged }
                for _ in 0..<count { _ = try string(); _ = try string() }
            }
            let kind: RemoteFile.Kind = switch (mode ?? 0o100000) & 0o170000 {
            case 0o040000: .folder
            case 0o100000, 0: .file
            case 0o120000: .link
            default: .other
            }
            return RemoteFile(name: name, kind: kind, size: size, modified: modified, permissions: mode.map { $0 & 0o777 })
        }
    }

    // MARK: Looking around

    /// The full path for a short one. "." is where the server starts.
    public func realPath(_ path: RemotePath) async throws -> RemotePath {
        let answer = try await ask(16, Self.string(path.bytes))
        guard answer.type == 104 else { throw try Self.problem(answer) ?? .damaged }
        var parser = Parser(answer.body)
        guard try parser.int() >= 1 else { throw SFTPProblem.damaged }
        return RemotePath(try parser.string())
    }

    /// Follows links, unless told not to.
    public func look(at path: RemotePath, followingLinks: Bool = true) async throws -> RemoteFile {
        let answer = try await ask(followingLinks ? 17 : 7, Self.string(path.bytes))
        guard answer.type == 105 else { throw try Self.problem(answer) ?? .damaged }
        var parser = Parser(answer.body)
        return try parser.file(path)
    }

    /// Everything in a folder, without "." and "..".
    public func list(_ folder: RemotePath) async throws -> [RemoteFile] {
        let handle = try await open(11, Self.string(folder.bytes))
        do {
            var files: [RemoteFile] = []
            while true {
                let answer = try await ask(12, handle)
                if Self.isEnd(answer) { break }
                guard answer.type == 104 else { throw try Self.problem(answer) ?? .damaged }
                var parser = Parser(answer.body)
                let count = try parser.int()
                guard count > 0 else { throw SFTPProblem.damaged } // it could go on like this forever
                for _ in 0..<count {
                    let name = RemotePath(try parser.string())
                    _ = try parser.string()
                    let file = try parser.file(name)
                    if ![Data(".".utf8), Data("..".utf8)].contains(name.bytes) { files.append(file) }
                }
                guard files.count <= Self.maxFiles else { throw SFTPProblem(kind: .refused, message: "This folder has too many files to show.") }
            }
            try? await order(4, handle)
            return files
        } catch {
            try? await order(4, handle)
            throw error
        }
    }

    /// Returns the handle as it goes into requests.
    private func open(_ type: UInt8, _ body: Data) async throws -> Data {
        let answer = try await ask(type, body)
        guard answer.type == 102 else { throw try Self.problem(answer) ?? .damaged }
        var parser = Parser(answer.body)
        return Self.string(try parser.string())
    }

    // MARK: Changing things

    public func makeFolder(_ path: RemotePath) async throws { try await order(14, Self.string(path.bytes) + Self.int(0)) }
    /// Never replaces an existing file: version 3 of the protocol refuses that.
    public func rename(_ path: RemotePath, to new: RemotePath) async throws { try await order(18, Self.string(path.bytes) + Self.string(new.bytes)) }

    /// Deletes a file, a link (but not what it points to) or a folder with everything in it.
    public func delete(_ path: RemotePath, _ kind: RemoteFile.Kind, depth: Int = 0) async throws {
        try Task.checkCancellation()
        guard kind == .folder else { return try await order(13, Self.string(path.bytes)) }
        guard depth < 100 else { throw SFTPProblem(kind: .refused, message: "The folders are nested too deeply.") }
        for file in try await list(path) {
            // A name with a slash in it could lead out of this folder.
            guard file.name.localName != nil || !file.name.bytes.contains(UInt8(ascii: "/")) else { throw SFTPProblem.damaged }
            try await delete(path.appending(file.name), file.kind, depth: depth + 1)
        }
        try await order(15, Self.string(path.bytes))
    }

    // MARK: Copying

    /// Copies one file from the server. The file on this Mac appears only once it is complete.
    public func download(_ path: RemotePath, to url: URL, progress: @escaping @Sendable (Int) -> Void) async throws {
        let handle = try await open(3, Self.string(path.bytes) + Self.int(1) + Self.int(0))
        let part = url.deletingLastPathComponent().appending(path: ".fairlead-\(UUID().uuidString.prefix(8)).part")
        do {
            let descriptor = Darwin.open(part.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
            guard descriptor >= 0 else { throw Self.local("This Mac couldn't write to the folder") }
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try await receive(handle, into: file, progress)
            do { try file.close() } catch { throw Self.local("This Mac couldn't save the file") }
            // Like a browser, so that macOS checks programs before they run for the first time.
            var values = URLResourceValues(), marked = part
            values.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Fairlead", kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
            try? marked.setResourceValues(values)
            // Fails rather than replacing a file that appeared meanwhile.
            guard renamex_np(part.path, url.path, UInt32(RENAME_EXCL)) == 0 else { throw Self.local("This Mac couldn't save the file") }
            try? await order(4, handle)
        } catch {
            try? FileManager.default.removeItem(at: part)
            try? await order(4, handle)
            throw error
        }
    }

    private static func local(_ text: String) -> SFTPProblem { SFTPProblem(kind: .local, message: "\(text): \(String(cString: strerror(errno))).") }

    private func receive(_ handle: Data, into file: FileHandle, _ progress: @Sendable (Int) -> Void) async throws {
        var pending: [Task<Data?, any Error>] = [], next: UInt64 = 0
        defer { pending.forEach { $0.cancel() } }
        func request(_ offset: UInt64, _ count: Int) -> Task<Data?, any Error> {
            Task {
                let answer = try await ask(5, handle + Self.long(offset) + Self.int(UInt32(count)))
                if Self.isEnd(answer) { return nil }
                guard answer.type == 103 else { throw try Self.problem(answer) ?? .damaged }
                var parser = Parser(answer.body)
                let data = try parser.string()
                guard !data.isEmpty, data.count <= count else { throw SFTPProblem.damaged }
                return data
            }
        }
        var offset: UInt64 = 0, ahead = 1
        while true {
            try Task.checkCancellation()
            while pending.count < ahead { pending.append(request(next, Self.chunk)); next += UInt64(Self.chunk) }
            ahead = min(ahead * 2, Self.window) // most files are small
            var got = 0
            guard var data = try await pending.removeFirst().value else { return }
            while true {
                do { try file.write(contentsOf: data) } catch { throw Self.local("This Mac couldn't save the file") }
                got += data.count
                progress(data.count)
                if got == Self.chunk { break }
                // A server may send less than was asked for.
                guard let more = try await request(offset + UInt64(got), Self.chunk - got).value else { return }
                data = more
            }
            offset += UInt64(Self.chunk)
        }
    }

    /// Copies one file to the server.
    /// - Parameter replacing: without it, an existing file is an error and stays as it is.
    public func upload(_ url: URL, to path: RemotePath, replacing: Bool, progress: @escaping @Sendable (Int) -> Void) async throws {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw Self.local("This Mac couldn't read \(url.lastPathComponent)") }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        // Write and create, and either start over or insist on a new file.
        let handle = try await open(3, Self.string(path.bytes) + Self.int(2 | 8 | (replacing ? 16 : 32)) + Self.int(0))
        var pending: [Task<Void, any Error>] = [], offset: UInt64 = 0
        do {
            while true {
                try Task.checkCancellation()
                let data: Data
                do { data = try file.read(upToCount: Self.chunk) ?? Data() } catch { throw Self.local("This Mac couldn't read \(url.lastPathComponent)") }
                if data.isEmpty { break }
                if pending.count >= Self.window { try await pending.removeFirst().value }
                let at = offset
                pending.append(Task {
                    try await order(6, handle + Self.long(at) + Self.string(data))
                    progress(data.count)
                })
                offset += UInt64(data.count)
            }
            for write in pending { try await write.value }
            pending = []
            try await order(4, handle) // some servers only say now that the disk is full
        } catch {
            for write in pending { _ = await write.result }
            try? await order(4, handle)
            if !replacing { try? await order(13, Self.string(path.bytes)) } // half a file is worse than none
            throw error
        }
    }
}
