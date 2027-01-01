import Foundation
import Synchronization

/// Copies files and whole folders in one go, and counts what happened.
public struct FileCopy: Sendable {
    public struct Result: Equatable, Sendable {
        public var files = 0
        /// Links, devices, and files that were there already.
        public var skipped = 0
        public init(files: Int = 0, skipped: Int = 0) { self.files = files; self.skipped = skipped }
    }

    let client: SFTPClient
    let onBytes: @Sendable (Int) -> Void
    private static let maxDepth = 100

    public init(_ client: SFTPClient, onBytes: @escaping @Sendable (Int) -> Void) { self.client = client; self.onBytes = onBytes }

    // MARK: From the server

    public func download(_ files: [RemoteFile], in folder: RemotePath, to place: URL) async throws -> Result {
        var result = Result()
        for file in files { try await download(file, folder.appending(file.name), to: place, depth: 0, &result) }
        return result
    }

    private func download(_ file: RemoteFile, _ path: RemotePath, to place: URL, depth: Int, _ result: inout Result) async throws {
        try Task.checkCancellation()
        // Only names that stay inside the chosen folder.
        guard let name = file.name.localName else { result.skipped += 1; return }
        // At the top, a link the user chose is followed. Inside a folder it could lead anywhere.
        let kind = file.kind == .link && depth == 0 ? try await client.look(at: path).kind : file.kind
        switch kind {
        case .file:
            try await client.download(path, to: Self.free(name, in: place), progress: onBytes)
            result.files += 1
        case .folder:
            guard depth < Self.maxDepth else { throw SFTPProblem(kind: .refused, message: "The folders are nested too deeply.") }
            let new = Self.free(name, in: place)
            do { try FileManager.default.createDirectory(at: new, withIntermediateDirectories: false) } catch {
                throw SFTPProblem(kind: .local, message: "This Mac couldn't make the folder \(name): \(error.localizedDescription)")
            }
            for inside in try await client.list(path) { try await download(inside, path.appending(inside.name), to: new, depth: depth + 1, &result) }
        case .link, .other: result.skipped += 1
        }
    }

    /// "name", or "name 2" and so on if that is taken. Nothing on this Mac is replaced.
    static func free(_ name: String, in folder: URL) -> URL {
        let plain = folder.appending(path: name, directoryHint: .notDirectory)
        func isTaken(_ url: URL) -> Bool { (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil }
        guard isTaken(plain) else { return plain }
        let ending = plain.pathExtension, stem = plain.deletingPathExtension().lastPathComponent
        for number in 2... {
            let next = folder.appending(path: ending.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ending)", directoryHint: .notDirectory)
            if !isTaken(next) { return next }
        }
        return plain
    }

    // MARK: To the server

    /// - Parameter replacing: without it, files that exist on the server are left alone and counted as skipped.
    public func upload(_ urls: [URL], to folder: RemotePath, replacing: Bool) async throws -> Result {
        var result = Result()
        for url in urls { try await upload(url, to: folder, replacing: replacing, depth: 0, &result) }
        return result
    }

    private func upload(_ url: URL, to folder: RemotePath, replacing: Bool, depth: Int, _ result: inout Result) async throws {
        try Task.checkCancellation()
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw SFTPProblem(kind: .local, message: "\(url.lastPathComponent) isn't there any more.") }
        // Finder shows names in one form and servers expect the usual composed one.
        let path = folder.appending(RemotePath(url.lastPathComponent.precomposedStringWithCanonicalMapping))
        switch info.st_mode & S_IFMT {
        case S_IFREG:
            let old = try? await client.look(at: path)
            if old != nil, !replacing { result.skipped += 1; return }
            try await client.upload(url, to: path, replacing: old != nil, progress: onBytes)
            result.files += 1
        case S_IFDIR:
            guard depth < Self.maxDepth else { throw SFTPProblem(kind: .refused, message: "The folders are nested too deeply.") }
            do { try await client.makeFolder(path) } catch let problem as SFTPProblem {
                // It may be there already.
                guard (try? await client.look(at: path))?.kind == .folder else { throw problem }
            }
            let inside = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            for next in inside.sorted(by: { $0.path < $1.path }) { try await upload(next, to: path, replacing: replacing, depth: depth + 1, &result) }
        default: result.skipped += 1
        }
    }
}

/// Adds up numbers from several threads.
public final class ByteCounter: Sendable {
    private let sum = Atomic(0)
    public init() {}
    public func add(_ count: Int) { sum.add(count, ordering: .relaxed) }
    public var total: Int { sum.load(ordering: .relaxed) }
}
