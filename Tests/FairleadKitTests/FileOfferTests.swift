import Foundation
import Testing
@testable import FairleadKit

@Suite struct FileOfferTests {
    private let folder: URL
    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "fairlead-offer-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    private func file(_ name: String, _ text: String = "x") throws -> URL {
        let url = folder.appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }
    private func read(_ offer: FileOffer, _ index: Int, at offset: UInt64 = 0, count: Int = 100) -> String? {
        var buffer = [UInt8](repeating: 0, count: count)
        let n = buffer.withUnsafeMutableBytes { offer.read(index, at: offset, into: $0.baseAddress!, count: count) }
        return n < 0 ? nil : String(decoding: buffer.prefix(n), as: UTF8.self)
    }

    @Test func listsFoldersBeforeTheirFilesAndReadsParts() throws {
        _ = try file("stuff/b/deep.txt", "deep")
        _ = try file("stuff/a.txt", "hello world")
        _ = try file("stuff/.DS_Store")
        let offer = try FileOffer([folder.appending(path: "stuff")])
        #expect(offer.entries.map(\.name) == ["stuff", "stuff/a.txt", "stuff/b", "stuff/b/deep.txt"])
        #expect(offer.title == "stuff" && offer.totalBytes == 15)
        #expect(read(offer, 1, at: 6, count: 3) == "wor")
        #expect(read(offer, 1, at: 11) == "", "the end")
        #expect(!offer.progress.isDone)
        _ = (read(offer, 1), read(offer, 3))
        #expect(offer.progress.isDone && offer.progress.bytes == 15)
    }

    @Test func givesNothingThatWasNotOffered() throws {
        let offer = try FileOffer([try file("a.txt", "abc"), try file("dir/c.txt").deletingLastPathComponent()])
        for index in [-1, 1, 3, 99, .max] { #expect(read(offer, index) == nil, "\(index)") }
        #expect(read(offer, 0, at: .max) == nil)
        #expect(read(offer, 0, at: 3) == "")
        offer.close()
        #expect(read(offer, 0) == nil)
    }

    @Test func leavesOutLinksAndSpecialFiles() throws {
        let secret = try file("secret.txt", "SECRET")
        _ = try file("dir/a.txt")
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "dir/link"), withDestinationURL: secret)
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "dir/up"), withDestinationURL: folder)
        #expect(mkfifo(folder.appending(path: "dir/pipe").path, 0o600) == 0)
        let offer = try FileOffer([folder.appending(path: "dir")])
        #expect(offer.entries.map(\.name) == ["dir", "dir/a.txt"])
        #expect(offer.skipped == 3)
        #expect(throws: FileProblem.self) { try FileOffer([folder.appending(path: "dir/link")]) }
    }

    @Test func aFileSwappedAfterwardsIsNotRead() throws {
        let secret = try file("secret.txt", "SECRET"), a = try file("a.txt", "abcdef"), b = try file("b.txt", "abcdef")
        let offer = try FileOffer([a, b])
        try FileManager.default.removeItem(at: a)
        try FileManager.default.createSymbolicLink(at: a, withDestinationURL: secret)
        #expect(read(offer, 0) == nil, "a link in its place")
        try FileManager.default.removeItem(at: b)
        try FileManager.default.linkItem(at: secret, to: b)
        #expect(read(offer, 1) == nil, "another file in its place")
    }

    @Test func aFileThatGrewIsOnlyReadToItsAnnouncedSize() throws {
        let a = try file("a.txt", "abc")
        let offer = try FileOffer([a])
        let handle = try FileHandle(forWritingTo: a)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("LATER".utf8))
        #expect(read(offer, 0) == "abc")
    }

    @Test func namesBecomeValidOnWindows() {
        var taken = Set<String>()
        let names = ["a:b?.txt", "CON", "nul.txt", "com1.log", "end. ", "...", "Same.txt", "same.TXT", "e\u{301}.txt", "new\nline"].map { FileOffer.windowsName($0, taken: &taken) }
        #expect(names == ["a_b_.txt", "_CON", "_nul.txt", "_com1.log", "end", "_", "Same.txt", "same (2).TXT", "\u{e9}.txt", "new_line"])
    }

    @Test func refusesTooLongPaths() throws {
        let deep = (0..<3).map { _ in String(repeating: "d", count: 90) }.joined(separator: "/")
        _ = try file("top/" + deep + "/f.txt")
        #expect(throws: FileProblem.self) { try FileOffer([folder.appending(path: "top")]) }
    }

    @Test func opensManyFilesWithoutRunningOut() throws {
        let urls = try (0..<400).map { try file("many/\($0).txt", "\($0)") }
        let offer = try FileOffer(urls)
        for i in 0..<400 { #expect(read(offer, i) == "\(i)") }
        #expect(offer.progress.isDone)
    }
}
