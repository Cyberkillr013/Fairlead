import Foundation

/// Why files can't be sent, for the user.
public struct FileProblem: LocalizedError {
    public let message: String
    init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// The files and folders the user dropped or pasted, ready to be read by a remote desktop.
///
/// The server only gets names and contents of what is listed here. It asks by number, never
/// by path. Links are left out, and a file that was swapped for another one since the user
/// chose it isn't read.
public final class FileOffer: @unchecked Sendable {
    public struct Entry: Sendable, Equatable {
        /// As Windows gets it, with "/" between the parts.
        public let name: String
        public let isFolder: Bool
        public let size: UInt64
        public let modified: Int64
        fileprivate let path: String
        fileprivate let device: dev_t, inode: ino_t
    }

    public static let mostEntries = 10_000

    public let entries: [Entry]
    /// Links and special files, such as sockets, that can't be sent.
    public let skipped: Int
    public let totalBytes: UInt64
    /// "report.pdf" or "3 items".
    public let title: String

    /// Held while reading, which can take long on a slow disk. Never taken on the main thread.
    private let reading = NSLock()
    private var open: [(index: Int, file: Int32)] = []
    /// For the numbers below, only ever held for a moment.
    private let lock = NSLock()
    private var sent: [Int: UInt64] = [:]
    private var finished: Set<Int> = []
    private var bytes: UInt64 = 0, closed = false

    /// Looks through the folders, so call this off the main thread.
    public init(_ urls: [URL]) throws {
        var entries: [Entry] = [], skipped = 0, topNames = Set<String>()
        func add(_ path: String, as name: String, depth: Int) throws {
            var info = stat()
            guard lstat(path, &info) == 0 else { throw FileProblem( "“\((path as NSString).lastPathComponent)” can't be read.") }
            let kind = info.st_mode & S_IFMT
            guard kind == S_IFREG || kind == S_IFDIR else { skipped += 1; return }
            // The limit of the format that Windows uses for this.
            guard name.utf16.count <= 259, depth <= 100 else {
                throw FileProblem( "The path to “\((path as NSString).lastPathComponent)” is too long for Windows.")
            }
            guard entries.count < Self.mostEntries else {
                throw FileProblem( "That's more than \(Self.mostEntries.formatted()) files. Pack them into one ZIP file first.")
            }
            let isFolder = kind == S_IFDIR
            entries.append(Entry(name: name, isFolder: isFolder, size: isFolder ? 0 : UInt64(max(info.st_size, 0)), modified: Int64(info.st_mtimespec.tv_sec),
                                 path: path, device: info.st_dev, inode: info.st_ino))
            guard isFolder else { return }
            try Task.checkCancellation()
            var names = Set<String>()
            for child in try FileManager.default.contentsOfDirectory(atPath: path).sorted() where child != ".DS_Store" {
                try add(path + "/" + child, as: name + "/" + Self.windowsName(child, taken: &names), depth: depth + 1)
            }
        }
        for url in urls {
            guard url.isFileURL else { throw FileProblem( "Only files and folders can be sent.") }
            let path = url.path(percentEncoded: false)
            let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
            try add(trimmed, as: Self.windowsName((trimmed as NSString).lastPathComponent, taken: &topNames), depth: 0)
        }
        guard !entries.isEmpty else { throw FileProblem( "There is nothing to send. Links and special files can't be sent.") }
        self.entries = entries
        self.skipped = skipped
        totalBytes = entries.reduce(0) { $0 &+ $1.size }
        title = urls.count == 1 ? entries[0].name : "\(urls.count) items"
    }

    deinit { open.forEach { Darwin.close($0.file) } }

    /// A name that Windows accepts and that no other name in the same folder has.
    static func windowsName(_ name: String, taken: inout Set<String>) -> String {
        let forbidden: Set<Character> = ["<", ">", ":", "\"", "/", "\\", "|", "?", "*"]
        var clean = String(name.precomposedStringWithCanonicalMapping.map { c in
            forbidden.contains(c) || c.unicodeScalars.contains { $0.value < 32 || $0.value == 127 } ? "_" : c
        })
        while let last = clean.last, last == "." || last == " " { clean.removeLast() }
        if clean.isEmpty { clean = "_" }
        let reserved = ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"] + ["COM", "LPT"].flatMap { p in "0123456789¹²³".map { p + String($0) } }
        if let stem = clean.split(separator: ".", omittingEmptySubsequences: false).first, reserved.contains(stem.trimmingCharacters(in: .whitespaces).uppercased()) {
            clean = "_" + clean
        }
        var result = clean, number = 2
        while !taken.insert(result.lowercased()).inserted {
            let dot = clean.dropFirst().lastIndex(of: ".") ?? clean.endIndex
            result = "\(clean[..<dot]) (\(number))\(clean[dot...])"
            number += 1
        }
        return result
    }

    // MARK: Reading

    /// Called by the connection when the server asks for a part of a file. Returns the number
    /// of bytes, 0 at the end, -1 if it can't be read.
    public func read(_ index: Int, at offset: UInt64, into buffer: UnsafeMutableRawPointer, count: Int) -> Int {
        guard entries.indices.contains(index), !entries[index].isFolder, count > 0, offset <= UInt64(Int64.max) else { return -1 }
        let entry = entries[index]
        guard offset < entry.size else { return 0 }
        // Never more than was announced, even if the file has grown.
        let wanted = Int(min(UInt64(count), entry.size - offset))
        return reading.withLock {
            guard !lock.withLock({ closed }), let file = descriptor(index) else { return -1 }
            var got = 0
            while got < wanted {
                let n = pread(file, buffer + got, wanted - got, off_t(offset) + off_t(got))
                if n < 0 && errno == EINTR { continue }
                if n < 0 { return -1 }
                if n == 0 { break }
                got += n
            }
            let end = offset + UInt64(got)
            return lock.withLock {
                guard !closed else { return -1 }
                let before = sent[index] ?? 0
                if end > before { sent[index] = end; bytes += end - before }
                if end == entry.size { finished.insert(index) }
                return got
            }
        }
    }

    private func descriptor(_ index: Int) -> Int32? {
        if let known = open.first(where: { $0.index == index }) { return known.file }
        let entry = entries[index]
        // O_NONBLOCK: never wait for a pipe that took the file's place.
        let file = Darwin.open(entry.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard file >= 0 else { return nil }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_dev == entry.device, info.st_ino == entry.inode else {
            Darwin.close(file)
            return nil
        }
        if open.count >= 8 { Darwin.close(open.removeFirst().file) }
        open.append((index, file))
        return file
    }

    /// How much the server has read, and whether that is everything.
    public var progress: (bytes: UInt64, isDone: Bool) {
        lock.withLock { (bytes, entries.indices.allSatisfy { entries[$0].isFolder || entries[$0].size == 0 || finished.contains($0) }) }
    }

    /// Nothing can be read any more. Doesn't wait for a read that is under way.
    public func close() {
        guard lock.withLock({ defer { closed = true }; return !closed }) else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            reading.withLock {
                open.forEach { Darwin.close($0.file) }
                open = []
            }
        }
    }
}
