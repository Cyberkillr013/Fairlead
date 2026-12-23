#if DEBUG
import AppKit
import FairleadKit

/// Debug builds only: `Fairlead --snapshot <folder>` draws the app's own windows to
/// PNG files and quits, to check layout. It uses example data in a temporary file
/// and never touches the user's connections or Keychain. Glass is composited by
/// macOS outside the app, so it does not appear in these images.
@MainActor
enum DebugSnapshot {
    struct NoVault: PasswordVault {
        func password(for id: String) throws -> String? { nil }
        func setPassword(_ password: String, for id: String) throws {}
        func deletePassword(for id: String) throws {}
        func storedIDs() throws -> Set<String> { [] }
    }

    static var editorPage: Editor.Page?
    /// A fake file for the import window to open by itself.
    static var snapshotImport: URL?
    static let file = FileManager.default.temporaryDirectory.appending(path: "fairlead-snapshot-\(UUID())/connections.json").path

    private static var folder: URL? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--snapshot"), args.indices.contains(i + 1) else { return nil }
        return URL(fileURLWithPath: args[i + 1])
    }
    static var isRequested: Bool { folder != nil }

    static func runIfRequested(_ model: AppModel) async {
        guard let folder else { return }
        func shot(_ name: String) async {
            try? await Task.sleep(for: .milliseconds(700))
            capture(to: folder.appendingPathComponent("\(name).png"))
        }
        NSApp.appearance = NSAppearance(named: .aqua)
        await shot("empty")
        model.addExamples()
        let ids = Dictionary(uniqueKeysWithValues: model.library.items.map { ($0.name, $0.id) })
        for name in ["dc01", "app03", "web-01"] { model.connect(ids[name]!) }
        model.toggleSplit()
        await shot("light")
        model.editing = model.library[ids["dc01"]!]
        await shot("edit-light")
        NSApp.appearance = NSAppearance(named: .darkAqua)
        await shot("edit-dark")
        model.editing = nil
        model.attempt("") { try model.library.backUpNow() }
        model.confirmDeleteForSnapshot(ids["Linux servers"]!)
        model.showsBackups = true
        await shot("backups-dark")
        model.showsBackups = false
        if let file = ProcessInfo.processInfo.environment["SNAPSHOT_IMPORT"] {
            snapshotImport = URL(filePath: file)
            model.showsImport = true
            await shot("import-dark")
            NSApp.appearance = NSAppearance(named: .aqua)
            await shot("import-light")
            model.showsImport = false
            if let plan = try? ImportFile.open(path: file).unlock(password: ""), (try? model.finishImport(plan)) != nil,
               let item = model.library.items.first(where: { !model.library.pendingReview(for: $0.id).isEmpty }) {
                for page in [Editor.Page.session, .more] {
                    editorPage = page
                    model.editing = item
                    await shot("editor-\(page)")
                    model.editing = nil
                    try? await Task.sleep(for: .milliseconds(500))
                }
                editorPage = nil
            }
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
        model.selection = ids["legacy-hmi"]
        if let port = ProcessInfo.processInfo.environment["SNAPSHOT_SSH_PORT"].flatMap(UInt16.init) { await walkThroughSSH(model, port, shot) }
        await shot("dark")
        try? FileManager.default.removeItem(at: URL(filePath: file).deletingLastPathComponent())
        exit(0)
    }

    /// Signs in to a local fake server through the real app code: unknown key, wrong
    /// password, right password, typing, then a server whose key has changed.
    private static func walkThroughSSH(_ model: AppModel, _ port: UInt16, _ shot: (String) async -> Void) async {
        func wait(_ what: String, _ done: () -> Bool) async {
            for _ in 0..<100 where !done() { try? await Task.sleep(for: .milliseconds(100)) }
            print(done() ? "ok: \(what)" : "FAILED: \(what)")
        }
        var item = Item(new: .ssh, name: "fake", host: "127.0.0.1", own: [.username: "tester"])
        item.port = port
        guard let id = try? model.library.save(item) else { return print("FAILED: save") }
        model.selection = id
        model.connect(id)
        guard let session = model.ssh[id] else { return print("FAILED: session") }
        await wait("unknown key is asked about") { if case .unknownKey = session.phase { true } else { false } }
        await shot("ssh-unknown")
        guard case .unknownKey(let key) = session.phase else { return }
        session.trust(key, remember: true)
        await wait("asks for the password") { session.question?.question.isAccountPassword == true }
        await shot("ssh-password")
        session.reply("wrong", save: false)
        await wait("asks again after a wrong one") { session.question != nil }
        session.reply("Fake-Passw0rd", save: false)
        await wait("connected") { session.phase == .connected }
        NSPasteboard(name: .init("unused")).clearContents()
        session.terminal.type("hello\r")
        await wait("typing reaches the server") { session.terminal.text.contains("you said: hello") }
        print(NSPasteboard.general.string(forType: .string) == "FAKE-CLIPBOARD" ? "FAILED: clipboard was replaced" : "ok: clipboard untouched")
        if let folder { session.terminal.snapshot(to: folder.appendingPathComponent("terminal.png")) }
        await shot("ssh-connected")
        session.terminal.type("exit\r")
        await wait("ends") { if case .ended = session.phase { true } else { false } }

        // Same address, another key: pretend the approved one was different.
        guard let other = ProcessInfo.processInfo.environment["SNAPSHOT_OTHER_KEY"].flatMap(parsePresentedKey) else { return }
        try? model.forgetIdentity(of: item)
        try? model.trustForSnapshot(item, other)
        session.start()
        await wait("changed key is blocked") { if case .changedKey = session.phase { true } else { false } }
        print(session.question == nil ? "ok: no password was asked for" : "FAILED: asked for a password")
        await shot("ssh-changed")
        session.dismissBlocked()
        model.closeSession(id)
    }

    private static func capture(to url: URL) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil && $0.canBecomeMain }),
              let view = (window.attachedSheet ?? window).contentView?.superview,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
#endif
