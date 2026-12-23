#if DEBUG
import AppKit
import CryptoKit
import SwiftUI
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
        stayInvisible()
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
        await walkThroughSettings(model, folder)
        await walkThroughTools(model, shot)
        model.selection = ids["legacy-hmi"]
        if let port = ProcessInfo.processInfo.environment["SNAPSHOT_RDP_PORT"].flatMap(UInt16.init) { await walkThroughRDP(model, port, shot) }
        if let port = ProcessInfo.processInfo.environment["SNAPSHOT_SSH_PORT"].flatMap(UInt16.init) { await walkThroughSSH(model, port, shot) }
        await shot("dark")
        try? FileManager.default.removeItem(at: URL(filePath: file).deletingLastPathComponent())
        exit(0)
    }

    /// Every settings page and the tool editor, in light and dark.
    private static func walkThroughSettings(_ model: AppModel, _ folder: URL) async {
        var ping = ExternalTool(), slow = ExternalTool()
        ping.name = "Ping"; ping.program = "/sbin/ping"; ping.arguments = ["-c4", "{host}"]
        slow.name = "Start VPN"; slow.program = "/bin/sleep"; slow.arguments = ["2"]; slow.waitsForExit = true
        model.attempt("") { try model.tools.store.save([ping, slow]) }
        func draw(_ view: some View, _ name: String) async {
            let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.toolbarStyle = .preference
            window.contentViewController = NSHostingController(rootView: view)
            window.orderFront(nil)
            defer { window.close() }
            for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                window.appearance = NSAppearance(named: appearance)
                try? await Task.sleep(for: .milliseconds(400))
                capture(window, to: folder.appendingPathComponent("\(name)-\(suffix).png"))
            }
        }
        for page in SettingsView.Page.allCases { await draw(SettingsView(model: model, page: page), "settings-\(page)") }
        await draw(ToolEditor(tool: ping, store: model.tools.store), "tool-editor")

        // The real window too, for its tab bar.
        let others = Set(NSApp.windows.map(ObjectIdentifier.init))
        let menu = NSApp.mainMenu?.items.first?.submenu
        if let i = menu?.items.firstIndex(where: { $0.keyEquivalent == "," }) { menu?.performActionForItem(at: i) }
        try? await Task.sleep(for: .milliseconds(1000))
        if let window = NSApp.windows.first(where: { $0.isVisible && !others.contains(ObjectIdentifier($0)) }) {
            capture(window, to: folder.appendingPathComponent("settings-window.png"))
            window.close()
        } else { print("FAILED: no settings window") }
    }

    /// Runs harmless tools through the real app code and looks at the log.
    private static func walkThroughTools(_ model: AppModel, _ shot: (String) async -> Void) async {
        guard let id = try? model.library.save(Item(new: .rdp, name: "behind-vpn", host: "vpn.corp.example", own: [.toolBefore: "Start VPN", .toolAfter: "Ping"])),
              let lost = try? model.library.save(Item(new: .ssh, name: "tool-missing", host: "b.corp.example", own: [.toolBefore: "Not here"])) else { return print("FAILED: save") }
        model.showsLog = true
        model.connect(id)
        await shot("tool-waiting-dark")
        await wait("connects after the tool") { model.tools.gate(id) == nil && model.layout.openTabs.contains(id) }
        model.closeSession(id)
        await wait("runs the tool afterwards") { model.log.entries.contains { $0.text.hasPrefix("Started Ping") } }
        model.connect(lost)
        await wait("unknown tool stops the connection") { if case .failed = model.tools.gate(lost) { model.ssh[lost] == nil } else { false } }
        model.log.add(.disconnected(.init(model.library[id]!), lost: true))
        model.selection = nil
        model.trackActiveSession()
        await shot("log-dark")
        NSApp.appearance = NSAppearance(named: .aqua)
        await shot("log-light")
        editorPage = .more
        model.editing = model.library[lost]
        await shot("editor-tools-light")
        model.editing = nil
        editorPage = nil
        model.closing = model.library[id]
        await shot("confirm-close-light")
        model.closing = nil
        try? await Task.sleep(for: .milliseconds(500))
        NSApp.appearance = NSAppearance(named: .darkAqua)
        model.closeSession(lost)
        model.showsLog = false
    }

    /// Signs in to a local fake server through the real app code: unknown key, wrong
    /// password, right password, typing, then a server whose key has changed.
    private static func walkThroughSSH(_ model: AppModel, _ port: UInt16, _ shot: (String) async -> Void) async {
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
        print("SERVER-SSH: cut"); fflush(stdout)
        await wait("SSH: notices the lost connection") { session.plan != nil }
        await shot("ssh-retrying")
        print("SERVER-SSH: back"); fflush(stdout)
        await wait("SSH: comes back without asking") { session.phase == .connected && session.plan == nil }
        session.terminal.type("exit\r")
        await wait("ends") { if case .ended = session.phase { true } else { false } }
        await wait("logs it all") {
            let log = model.log.entries.map(\.text)
            return ["Connecting to fake", "Trusted the host key of fake", "Connected to fake", "Disconnected from fake"].allSatisfy { text in log.contains { $0.hasPrefix(text) } }
        }
        await toolsAroundSSH(model, item)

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

    /// A saved connection with a tool before and after, restarted from inside its tab.
    private static func toolsAroundSSH(_ model: AppModel, _ base: Item) async {
        var item = base
        item.name = "with-tools"
        item.own = [.username: "tester", .toolBefore: "Start VPN", .toolAfter: "Ping"]
        guard let id = try? model.library.save(item) else { return print("FAILED: save") }
        func count(_ text: String) -> Int { model.log.entries.count { $0.text.hasPrefix(text) && $0.text.contains("with-tools") } }
        model.connect(id)
        print(model.ssh[id] == nil ? "ok: waits for the tool" : "FAILED: connected before the tool")
        for round in 1...2 {
            await wait("asks for the password, round \(round)") { model.ssh[id]?.question != nil }
            print(count("Started Start VPN") == round ? "ok: the tool ran first" : "FAILED: the tool didn't run first")
            guard let session = model.ssh[id] else { return }
            session.reply("Fake-Passw0rd", save: false)
            await wait("connected") { session.phase == .connected }
            session.terminal.type("exit\r")
            await wait("the tool runs afterwards") { count("Started Ping") == round }
            if round == 1 { session.start() } // what the tab's own Reconnect button does
        }
        model.closeSession(id)
        print(count("Started Ping") == 2 ? "ok: only once per session" : "FAILED: ran again on closing")
    }

    private static func wait(_ what: String, _ done: () -> Bool) async {
        for _ in 0..<100 where !done() { try? await Task.sleep(for: .milliseconds(100)) }
        print(done() ? "ok: \(what)" : "FAILED: \(what)")
    }

    /// The same for a remote desktop, against Scripts/fake-rdp-server.sh. Commands for
    /// the server go to standard output as "SERVER: …"; the script that runs this passes them on.
    private static func walkThroughRDP(_ model: AppModel, _ port: UInt16, _ shot: (String) async -> Void) async {
        func wait(_ what: String, _ done: () -> Bool) async {
            for _ in 0..<120 where !done() { try? await Task.sleep(for: .milliseconds(100)) }
            print(done() ? "ok: \(what)" : "FAILED: \(what)")
        }
        func server(_ command: String) { print("SERVER: \(command)"); fflush(stdout) }
        let environment = ProcessInfo.processInfo.environment
        var item = Item(new: .rdp, name: "fake-desktop", host: "127.0.0.1", own: [.username: environment["SNAPSHOT_RDP_USER"] ?? "", .clipboard: "on"])
        item.port = port
        guard let id = try? model.library.save(item) else { return print("FAILED: save") }
        model.selection = id
        model.connect(id)
        guard let session = model.rdp[id] else { return print("FAILED: session") }
        let password = environment["SNAPSHOT_RDP_PASSWORD"] ?? ""
        await wait("asks for the password") { session.phase == .needsPassword(wrong: false) }
        session.signIn(username: session.options.username, password: "wrong", save: false)
        await wait("unknown certificate is asked about") { if case .unknownCertificate = session.phase { true } else { false } }
        await shot("rdp-unknown")
        if case .unknownCertificate(let c) = session.phase { print("fingerprint: \(c.fingerprint.replacing("\n", with: " "))") }
        session.trust(remember: true)
        await wait("wrong password is refused") { session.phase == .needsPassword(wrong: true) }
        await shot("rdp-password")
        session.signIn(username: session.options.username, password: password, save: false)
        await wait("connected") { session.phase == .connected }
        await wait("picture arrives") { session.screen.view.pictureSize.width > 0 }
        try? await Task.sleep(for: .seconds(1))
        if let folder { session.screen.view.savePicture(to: folder.appendingPathComponent("rdp-picture.png")) }
        await shot("rdp-connected")
        await dragWindow(session)
        if let folder { session.screen.view.savePicture(to: folder.appendingPathComponent("rdp-resized-picture.png")) }
        await shot("rdp-resized")
        session.screen.view.testInput()
        await dropFiles(session)
        try? await Task.sleep(for: .seconds(1))
        server("drop")
        await wait("notices the lost connection") { if case .reconnecting = session.phase { true } else { false } }
        await shot("rdp-reconnecting")
        await wait("reconnects by itself") { session.phase == .connected }
        await wait("the blurred picture is gone again") { session.lastPicture == nil }
        server("cert 2")
        try? await Task.sleep(for: .milliseconds(500))
        server("drop")
        await wait("a changed certificate is blocked on reconnect") { if case .changedCertificate = session.phase { true } else { false } }
        await shot("rdp-changed")
        session.dismissCertificate()
        model.closeSession(id)
        server("cert 1")
        if let hop = environment["SNAPSHOT_HOP_PORT"].flatMap(UInt16.init) {
            var jump = Item(new: .ssh, name: "jump", host: "127.0.0.1", own: [.username: "tester"])
            jump.port = hop
            guard let jumpID = try? model.library.save(jump) else { return print("FAILED: save jump") }
            model.attempt("") { try model.library.set(.tunnel, to: jumpID, for: id) }
            model.connect(id)
            guard let tunnelled = model.rdp[id], let guide = tunnelled.guide else { return print("FAILED: no way through the jump server") }
            await wait("the server on the way is asked about first") { if case .unknown = guide.keyState { true } else { false } }
            await shot("rdp-tunnel-key")
            if case .unknown(let key) = guide.keyState { guide.trust(key, remember: true) }
            await wait("its own password is asked for") { guide.question != nil }
            await shot("rdp-tunnel-password")
            guide.reply("Fake-Passw0rd", save: false)
            await wait("then the desktop's password") { tunnelled.phase == .needsPassword(wrong: false) }
            tunnelled.signIn(username: tunnelled.options.username, password: password, save: false)
            await wait("the desktop's certificate is judged for the real address") { tunnelled.phase == .connected }
            await shot("rdp-tunnel-connected")
            print("SERVER-HOP: quit"); fflush(stdout)
            await wait("ends when the server on the way goes away") { if case .connected = tunnelled.phase { false } else { true } }
            await wait("says why and keeps trying") { if case .reconnecting(let plan) = tunnelled.phase { !plan.reason.isEmpty && tunnelled.lastPicture != nil } else { false } }
            await shot("rdp-retrying")
            await wait("gives up when the time is over") { if case .ended(title: "Disconnected", _) = tunnelled.phase { true } else { false } }
            await shot("rdp-gave-up")
            model.closeSession(id)
        }
        server("quit")
    }

    /// Drops a folder and a larger file. The test script compares what the server got.
    private static func dropFiles(_ session: RDPSession) async {
        func wait(_ what: String, _ done: () -> Bool) async {
            for _ in 0..<200 where !done() { try? await Task.sleep(for: .milliseconds(100)) }
            print(done() ? "ok: \(what)" : "FAILED: \(what), \(session.files.state)")
        }
        let place = FileManager.default.temporaryDirectory.appending(path: "fairlead-drop-\(UUID())")
        defer { try? FileManager.default.removeItem(at: place) }
        let folder = place.appending(path: "Projekt Übersicht"), big = place.appending(path: "big.bin")
        do {
            try FileManager.default.createDirectory(at: folder.appending(path: "empty"), withIntermediateDirectories: true)
            try Data("hello".utf8).write(to: folder.appending(path: "note.txt"))
            try Data().write(to: folder.appending(path: "nothing.txt"))
            try FileManager.default.createSymbolicLink(at: folder.appending(path: "link"), withDestinationURL: URL(filePath: "/etc/hosts"))
            var bytes = [UInt8](repeating: 0, count: 30_000_000)
            arc4random_buf(&bytes, bytes.count)
            try Data(bytes).write(to: big)
            for (name, url) in [("big.bin", big), ("note.txt", folder.appending(path: "note.txt")), ("nothing.txt", folder.appending(path: "nothing.txt"))] {
                print("sent \(name) \(SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined())")
            }
        } catch { return print("FAILED: test files \(error)") }
        let view = session.screen.view
        print(view.onFiles([folder, big], NSPoint(x: 200, y: 200)) ? "ok: takes dropped files" : "FAILED: doesn't take files")
        await wait("the server fetches the files") { if case .done = session.files.state { true } else { false } }
        if let folder = Self.folder { capture(to: folder.appendingPathComponent("rdp-files.png")) }
        await wait("the files are withdrawn again") { session.files.state == .idle }
    }

    /// Resizes the window 60 times a second for some seconds, as dragging its corner does.
    private static func dragWindow(_ session: RDPSession) async {
        guard let window = session.screen.view.window else { return print("FAILED: no window") }
        // macOS remembers the size, so every run would start with a smaller window.
        window.setFrame(NSRect(x: window.frame.minX, y: window.frame.minY, width: 1250, height: 780), display: true)
        try? await Task.sleep(for: .seconds(1))
        let view = session.screen.view, start = window.frame, clock = ContinuousClock()
        var sizes: [String] = [], stayed = true, black = 0, worst = Duration.zero, before = clock.now
        for step in 1...240 {
            let part = CGFloat(step) / 240, wave = sin(part * .pi * 3)
            window.setFrame(NSRect(x: start.minX, y: start.minY, width: (start.width + 260 * wave).rounded(), height: (start.height + 130 * wave - 40 * part).rounded()), display: true)
            try? await Task.sleep(for: .milliseconds(16))
            worst = max(worst, before.duration(to: clock.now)); before = clock.now
            let now = view.shown, name = "\(now.width)x\(now.height)"
            if sizes.last != name { sizes.append(name); if view.hasBlackCorner { black += 1 } }
            stayed = stayed && session.phase == .connected
        }
        let ended = clock.now
        while !view.shown.fits, ended.duration(to: clock.now) < .seconds(5) { try? await Task.sleep(for: .milliseconds(10)) }
        let late = ended.duration(to: clock.now), pixels = view.convertToBacking(view.bounds.size)
        print("resize: \(sizes.count) pictures while dragging, fits \(late) after letting go, longest pause \(worst), shown \(view.shown), view \(pixels)")
        print(stayed ? "ok: stays connected while resizing" : "FAILED: lost the connection while resizing")
        print(sizes.count >= 6 ? "ok: the desktop follows during the drag" : "FAILED: the desktop didn't follow")
        print(black == 0 ? "ok: never shows an unfinished picture" : "FAILED: \(black) unfinished pictures")
        print(view.shown.fits && late < .seconds(1.5) ? "ok: fits exactly afterwards" : "FAILED: doesn't fit")
    }

    /// Tests must not get in the way of whoever is using this Mac: no Dock icon, and every
    /// window is fully transparent and lets clicks through. The images still show them.
    private static func hideWindows() { for window in NSApp.windows { window.alphaValue = 0; window.ignoresMouseEvents = true } }
    private static func stayInvisible() {
        NSApp.setActivationPolicy(.accessory)
        hideWindows()
        for name in [NSWindow.didUpdateNotification, NSWindow.willBeginSheetNotification, NSWindow.didBecomeKeyNotification, NSWindow.didChangeOcclusionStateNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { hideWindows() } }
        }
    }

    private static func capture(to url: URL) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil && $0.canBecomeMain }) else { return }
        capture(window, to: url)
    }

    private static func capture(_ window: NSWindow, to url: URL) {
        guard let view = (window.attachedSheet ?? window).contentView?.superview,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
#endif
