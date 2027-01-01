#if DEBUG
import AppKit
import SwiftUI
import WebKit
import FairleadKit

/// Uses the real app code against fake servers on 127.0.0.1, one kind of connection at a
/// time. Started by Scripts/test-app.py, which passes lines with "SERVER: " on to the server.
extension DebugSnapshot {
    private static var environment: [String: String] { ProcessInfo.processInfo.environment }
    /// The part to run, such as "telnet".
    static var netKind: String? { environment["SNAPSHOT_NET"] }
    private static let secret = "Fake-Passw0rd"
    private static func port(_ name: String) -> UInt16 { environment[name].flatMap(UInt16.init) ?? 0 }
    private static func server(_ command: String) { print("SERVER: \(command)"); fflush(stdout) }
    private static func check(_ what: String, _ ok: Bool, _ more: String = "") { print(ok ? "ok: \(what)" : "FAILED: \(what) \(more)") }

    static func walkThroughNet(_ kind: String, _ model: AppModel, _ shot: (String) async -> Void) async {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        model.showsLog = true
        switch kind {
        case "vnc": await walkThroughVNC(model, shot)
        case "sftp": await walkThroughSFTP(model, shot)
        case "web": await walkThroughWeb(model, shot)
        case "telnet": await walkThroughTelnet(model, shot)
        default: print("FAILED: unknown part \(kind)")
        }
        print("DONE"); fflush(stdout)
    }

    private static func save(_ model: AppModel, _ kind: ItemKind, _ name: String, port: UInt16, own: [Field: String] = [:], password: PasswordChange = .set(secret)) -> String {
        var item = Item(new: kind, name: name, host: "127.0.0.1", own: own.merging([.username: "tester"]) { own, _ in own })
        item.port = port
        guard let id = try? model.library.save(item, password: password) else { print("FAILED: save \(name)"); return "" }
        model.selection = id
        return id
    }

    /// A fake SSH server that leads to the others.
    private static func jumpServer(_ model: AppModel) -> String { save(model, .ssh, "jump", port: port("SNAPSHOT_SSH_PORT")) }

    /// Trusts the key of the server on the way. Its password is saved.
    private static func passJump(_ guide: TunnelGuide?) async {
        await wait("asks about the server on the way") { if case .unknown = guide?.keyState { true } else { false } }
        if case .unknown(let key) = guide?.keyState { guide?.trust(key, remember: true) }
    }

    private static func isEnded(_ session: NetSession, _ title: String) -> Bool { if case .ended(title, _) = session.phase { true } else { false } }
    private static func isRetrying(_ session: NetSession) -> Bool { if case .reconnecting = session.phase { true } else { false } }
    private static func logged(_ model: AppModel, _ text: String) -> Bool { model.log.entries.contains { $0.text.hasPrefix(text) } }

    private static func waitForLog(_ what: String, _ model: AppModel, _ texts: [String]) async {
        await wait(what) { texts.allSatisfy { logged(model, $0) } }
        let missing = texts.filter { !logged(model, $0) }
        if !missing.isEmpty { print("-- missing: \(missing), the log has: \(model.log.entries.map(\.text))") }
    }

    // MARK: VNC and Macs

    private static func walkThroughVNC(_ model: AppModel, _ shot: (String) async -> Void) async {
        let back: UInt32 = 0x2F6F6B, bar: UInt32 = 0x16302F, window: UInt32 = 0xF2EFE6, square: UInt32 = 0x2050E0
        /// One point in each of the parts that the server sends in different encodings.
        func isWhole(_ view: VNCView, _ height: Int) -> Bool {
            view.pixel(5, 5) == bar && view.pixel(700, 200) == back && view.pixel(130, 100) == window && view.pixel(700, height - 30) == back && view.pixel(700, height - 5) == back
        }
        func click(_ view: VNCView, _ x: CGFloat, _ y: CGFloat) {
            // Where that point of the desktop is in the view.
            let size = view.pictureSize, scale = min(view.bounds.width / size.width, view.bounds.height / size.height)
            let place = NSPoint(x: (view.bounds.width - size.width * scale) / 2 + (x + 0.5) * scale, y: (view.bounds.height - size.height * scale) / 2 + (y + 0.5) * scale)
            for (type, down) in [(NSEvent.EventType.leftMouseDown, true), (.leftMouseUp, false)] {
                guard let event = NSEvent.mouseEvent(with: type, location: view.convert(place, to: nil), modifierFlags: [], timestamp: 0, windowNumber: view.window?.windowNumber ?? 0,
                                                     context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { continue }
                if down { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
            }
        }
        func press(_ view: VNCView, _ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: view.window?.windowNumber ?? 0, context: nil,
                                                   characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else { continue }
                if type == .keyDown { view.keyDown(with: event) } else { view.keyUp(with: event) }
            }
        }

        let id = save(model, .vnc, "desk", port: port("SNAPSHOT_NET_PORT"), own: [.username: ""], password: .set("Fake-wrong"))
        model.connect(id)
        guard let session = model.others[id] as? VNCSession else { return print("FAILED: session") }
        await wait("VNC says that the saved password was wrong") { session.signIn?.wrong == true }
        check("with the server's words, and only once", session.signIn?.reason == "Authentication fail" && session.signIn?.needsUsername == false)
        await shot("vnc-password")
        session.signIn(username: "", password: secret, save: true)
        await wait("VNC shows the desktop") { session.phase == .connected && isWhole(session.view, 500) }
        await wait("saves the password that worked") { (try? model.library.savedPassword(for: id)) == secret }
        await shot("vnc")
        click(session.view, 300, 200)
        await wait("a click arrives and its picture comes back") { session.view.pixel(305, 205) == square && session.view.pixel(295, 205) == window }
        press(session.view, 0x24, "\r")
        press(session.view, 0x00, "a")
        press(session.view, 0x00, "a", .command) // must not arrive: it would open a menu there
        press(session.view, 0x29, "é")
        session.view.copy(nil)
        server("copy FAKE-CLIPBOARD")
        server("size 640 400")
        await wait("follows a new size") { session.view.pictureSize == CGSize(width: 640, height: 400) && session.view.pixel(600, 395) == back }
        check("the clipboard is untouched", NSPasteboard.general.string(forType: .string) != "FAKE-CLIPBOARD")
        server("drop")
        await wait("notices the lost connection") { isRetrying(session) }
        await shot("vnc-retrying")
        await wait("comes back without asking") { session.phase == .connected && session.signIn == nil && isWhole(session.view, 500) }
        await waitForLog("logs it", model, ["Connected to desk", "Lost the connection to desk"])
        model.closeSession(id)

        let mac = save(model, .ard, "mac-mini", port: port("SNAPSHOT_NET_PORT2"), own: [.screenSize: "actual"])
        model.connect(mac)
        guard let apple = model.others[mac] as? VNCSession else { return print("FAILED: Mac session") }
        await wait("a Mac takes the name and password") { apple.phase == .connected && isWhole(apple.view, 500) }
        await wait("at its actual size") { apple.view.frame.size == CGSize(width: 800, height: 500) }
        apple.view.copy(nil)
        // Command-Tab: Command goes down here and up in another app.
        if let command = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
                                          characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 0x37) { apple.view.flagsChanged(with: command) }
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: apple.view.window)
        press(apple.view, 0x0D, "w") // back again: a plain W, not Command-W
        await shot("ard")
        model.closeSession(mac)

        let wrong = save(model, .ard, "not-a-mac", port: port("SNAPSHOT_NET_PORT"))
        model.connect(wrong)
        await wait("another server isn't taken for a Mac") { if case .ended("Couldn't connect", let why)? = model.others[wrong]?.phase { why.contains("Apple's sign-in") } else { false } }
        await shot("ard-refused")
        model.closeSession(wrong)

        let far = save(model, .vnc, "far-desk", port: port("SNAPSHOT_NET_PORT"), own: [.tunnel: jumpServer(model), .viewOnly: "on"])
        model.connect(far)
        guard let tunnelled = model.others[far] as? VNCSession else { return print("FAILED: session through SSH") }
        await passJump(tunnelled.guide)
        await wait("VNC works through SSH") { tunnelled.phase == .connected && isWhole(tunnelled.view, 500) }
        click(tunnelled.view, 50, 50) // only looking
        press(tunnelled.view, 0x01, "s")
        try? await Task.sleep(for: .milliseconds(300))
        check("view only sends nothing", tunnelled.view.pixel(55, 55) == back)
        await shot("vnc-tunnel")
        model.closeSession(far)
    }

    // MARK: SFTP

    private static func walkThroughSFTP(_ model: AppModel, _ shot: (String) async -> Void) async {
        guard let folder else { return }
        let there = folder.appending(path: "there"), here = folder.appending(path: "here"), manager = FileManager.default
        func names(_ session: SFTPSession) -> [String] { session.files.map(\.name.text).sorted() }
        func isDone(_ session: SFTPSession, _ files: Int, skipped: Int = 0) -> Bool { session.copies.last?.state == .done(.init(files: files, skipped: skipped)) }

        let id = save(model, .sftp, "files", port: port("SNAPSHOT_NET_PORT"), password: .ask)
        model.connect(id)
        guard let session = model.others[id] as? SFTPSession else { return print("FAILED: session") }
        await wait("SFTP asks about the host key") { if case .unknown = session.guide?.keyState { true } else { false } }
        check("and doesn't call it a server on the way", session.guide?.server.onTheWayTo == nil)
        if case .unknown(let key) = session.guide?.keyState { session.guide?.trust(key, remember: true) }
        await wait("asks for the password") { session.guide?.question != nil }
        await shot("sftp-password")
        session.guide?.reply(secret, save: true)
        await wait("lists the folder") { session.phase == .connected && names(session) == ["a folder", "notes.txt", "shortcut"] }
        await wait("saves the password that worked") { (try? model.library.savedPassword(for: id)) == secret }
        check("knows the host key now", model.library[id].flatMap(model.trustedIdentity)?.title == "Trusted host key")
        await shot("sftp")
        session.open(session.files.first { $0.name.text == "shortcut" }!)
        await wait("follows a link to a folder") { session.folder.text.hasSuffix("/there/a folder") && names(session) == ["inside.txt"] }
        session.goUp()
        await wait("goes up") { session.folder.text.hasSuffix("/there") && session.canGoUp }
        session.download(session.files.filter { $0.kind != .link }, to: here)
        await wait("downloads a file and a folder") { isDone(session, 2) }
        check("they are there", manager.contentsEqual(atPath: there.appending(path: "a folder").path, andPath: here.appending(path: "a folder").path))
        session.upload([here.appending(path: "up.txt")])
        await wait("uploads and shows it") { isDone(session, 1) && names(session).contains("up.txt") }
        session.upload([here.appending(path: "up.txt")])
        check("asks before it replaces", session.conflict?.names == ["up.txt"])
        await shot("sftp-conflict")
        session.resolveConflict(replacing: false)
        await wait("skips it") { isDone(session, 0, skipped: 1) }
        session.makeFolder("new")
        await wait("makes a folder") { names(session).contains("new") }
        if let made = session.files.first(where: { $0.name.text == "new" }) { session.rename(made, to: "notes.txt") }
        await wait("doesn't rename over a file") { session.problem?.contains("exists already") == true }
        await shot("sftp-problem")
        if let made = session.files.first(where: { $0.name.text == "new" }) { session.rename(made, to: "renamed") }
        await wait("renames") { names(session).contains("renamed") }
        session.delete(session.files.filter { ["renamed", "up.txt"].contains($0.name.text) })
        await wait("deletes") { names(session) == ["a folder", "notes.txt", "shortcut"] && !manager.fileExists(atPath: there.appending(path: "renamed").path) }
        await session.go(to: "/nonexistent")
        check("a wrong path is only a message", session.problem != nil && session.phase == .connected)
        await session.go(to: "a folder")
        // End only the ssh of this session, as a network failure would.
        killChildren()
        await wait("notices the lost connection") { isRetrying(session) }
        await wait("comes back to the same folder") { session.phase == .connected && session.folder.text.hasSuffix("/a folder") && names(session) == ["inside.txt"] }
        await waitForLog("logs it", model, ["Trusted the host key of files", "Connected to files", "Copied 2 files from files", "Copied 1 file to files", "Deleted 2 items on files", "Lost the connection to files"])
        check("without file names", !model.log.entries.contains { $0.text.contains("notes.txt") })
        model.closeSession(id)

        let far = save(model, .sftp, "far-files", port: port("SNAPSHOT_NET_PORT"), own: [.tunnel: jumpServer(model), .remoteFolder: "a folder"])
        model.connect(far)
        guard let tunnelled = model.others[far] as? SFTPSession else { return print("FAILED: session through SSH") }
        await passJump(tunnelled.guide)
        await wait("SFTP works through SSH, and starts in the chosen folder") { tunnelled.phase == .connected && names(tunnelled) == ["inside.txt"] }
        await shot("sftp-tunnel")
        model.closeSession(far)

        let none = save(model, .sftp, "no-files", port: port("SNAPSHOT_SSH_PORT"))
        model.connect(none)
        await wait("says that a server has no SFTP") { if case .ended("Couldn't connect", let why)? = model.others[none]?.phase { why.contains("doesn't offer SFTP") } else { false } }
        await shot("sftp-none")
        model.closeSession(none)
        await wait("no ssh is left over") { children().isEmpty }
    }

    private static func children() -> [pid_t] {
        var list = [pid_t](repeating: 0, count: 64)
        let count = proc_listchildpids(getpid(), &list, Int32(MemoryLayout<pid_t>.size * list.count))
        return list.prefix(Int(max(0, count))).filter { $0 > 0 }
    }
    private static func killChildren() { children().forEach { kill($0, SIGKILL) } }

    // MARK: Web

    private static func walkThroughWeb(_ model: AppModel, _ shot: (String) async -> Void) async {
        let secure = port("SNAPSHOT_NET_PORT"), plain = port("SNAPSHOT_NET_PORT2")
        func open(_ id: String) -> WebSession? { model.connect(id); return model.others[id] as? WebSession }
        func isAt(_ session: WebSession, _ path: String) -> Bool { session.phase == .connected && session.url?.path == path && !session.isLoading }
        func pageText(_ session: WebSession) async -> String { (try? await session.view?.evaluateJavaScript("document.body.innerText")) as? String ?? "" }

        let id = save(model, .https, "portal", port: secure, own: [.webPath: "/private"])
        guard let session = open(id) else { return print("FAILED: session") }
        await wait("asks about the unknown certificate") { if case .unknown = session.certificateState { true } else { false } }
        if case .unknown(let details)? = session.certificateState {
            check("shows whose it is", details.issuedTo.contains("fake-0.example") && !details.nameMatches && details.reasons.contains { $0.contains("signed it itself") })
        }
        await shot("web-certificate")
        server("mark trusting now")
        session.trust(remember: true)
        await wait("signs in with the saved password") { isAt(session, "/private") }
        check("shows the page", await pageText(session).contains("Fake page /private"))
        check("trusts it from now on", model.library[id].flatMap(model.trustedIdentity)?.title == "Trusted certificate")
        await shot("web")
        _ = try? await session.view?.evaluateJavaScript("location.href = '/two'")
        await wait("goes to another page") { isAt(session, "/two") && session.canGoBack }
        session.goBack()
        await wait("goes back") { isAt(session, "/private") }
        _ = try? await session.view?.evaluateJavaScript("location.href = '/app'")
        try? await Task.sleep(for: .milliseconds(500))
        check("a page can't open another app", isAt(session, "/private"))
        _ = try? await session.view?.evaluateJavaScript("location.href = '/down'")
        await wait("asks before a page without encryption") { session.unencryptedPage?.path == "/plain" }
        await shot("web-downgrade")
        session.stayEncrypted()
        check("stays", isAt(session, "/private") && session.warning == nil)
        _ = try? await session.view?.evaluateJavaScript("location.href = '/down'")
        await wait("asks again") { session.unencryptedPage != nil }
        session.continueUnencrypted()
        await wait("goes on, and says that it isn't encrypted") { isAt(session, "/plain") && session.warning?.contains("isn't encrypted") == true }
        session.goHome()
        await wait("and back") { isAt(session, "/private") && session.warning == nil }
        _ = try? await session.view?.evaluateJavaScript("location.href = '/bare'")
        await wait("an unencrypted page asks, although the password was used already") { session.signIn?.offersSaved == true && session.signIn?.isEncrypted == false }
        session.declineSaved()
        check("and typing one comes with the warning", session.signIn?.isEncrypted == false && session.signIn?.offersSaved == false)
        session.cancelSignIn()
        session.goHome()
        await wait("and back again") { isAt(session, "/private") && session.warning == nil }
        _ = try? await session.view?.evaluateJavaScript("location.href = '/cookie'")
        await wait("gets a cookie") { isAt(session, "/cookie") }
        // The first question for a password comes from a page without encryption.
        let mixed = save(model, .https, "mixed", port: secure, own: [.webPath: "/bare"])
        guard let bare = open(mixed) else { return print("FAILED: mixed session") }
        await wait("asks before the page without encryption") { bare.unencryptedPage != nil }
        bare.continueUnencrypted()
        await wait("asks before the saved password goes there") { bare.signIn?.offersSaved == true }
        await shot("web-bare-password")
        server("mark sending unencrypted")
        bare.sendSaved()
        await wait("sends it after that, and says that the page isn't encrypted") { isAt(bare, "/private") && bare.warning?.contains("isn't encrypted") == true }
        model.closeSession(mixed)
        checkDefaultSignIn(model, port: secure)

        server("cert")
        model.reconnect(id)
        guard let again = model.others[id] as? WebSession else { return print("FAILED: second session") }
        await wait("blocks a changed certificate") { if case .changed = again.certificateState { true } else { false } }
        await shot("web-changed")
        again.dismissCertificate()
        await waitForLog("logs it all", model, ["Trusted the certificate of portal", "Connected to portal", "Disconnected from portal", "Blocked portal"])
        model.closeSession(id)

        let old = save(model, .http, "old-portal", port: plain, own: [.webPath: "/private"])
        guard let unencrypted = open(old) else { return print("FAILED: HTTP session") }
        await wait("HTTP asks before it sends the password") { unencrypted.signIn?.offersSaved == true }
        await shot("web-plain-password")
        unencrypted.declineSaved()
        await shot("web-sign-in")
        unencrypted.signIn(username: "tester", password: "Fake-wrong", save: true)
        await wait("says that the password was wrong") { unencrypted.signIn?.wrong == true }
        check("a wrong one isn't saved", (try? model.library.savedPassword(for: old)) == secret)
        unencrypted.signIn(username: "tester", password: secret, save: true)
        await wait("HTTP signs in") { isAt(unencrypted, "/private") }
        await shot("web-plain")
        model.closeSession(old)

        // The same address, but as the SSH server sees it. The server's log shows the way.
        let far = save(model, .https, "far-portal", port: secure, own: [.tunnel: jumpServer(model), .webPath: "/far"])
        if let item = model.library[far] { try? model.forgetIdentity(of: item) }
        guard let tunnelled = open(far) else { return print("FAILED: session through SSH") }
        await passJump(tunnelled.guide)
        await wait("asks about the certificate through SSH") { if case .unknown = tunnelled.certificateState { true } else { false } }
        tunnelled.trust(remember: false)
        await wait("a page loads through SSH") { isAt(tunnelled, "/far") }
        check("WebKit keeps no file about the server", await WKContentRuleListStore.default().availableIdentifiers()?.contains { $0.hasPrefix(WebSession.rulesPrefix) } == false)
        check("trusted for this session only", tunnelled.trustedOnce && model.library[far].flatMap(model.trustedIdentity) == nil)
        let direct = try? await tunnelled.view?.callAsyncJavaScript("""
            const frame = document.body.appendChild(document.createElement('iframe'))
            for (const w of [window, frame.contentWindow]) {
                if (!w.RTCPeerConnection) continue
                const c = new w.RTCPeerConnection({iceServers: [{urls: 'stun:127.0.0.1:' + port}]})
                c.createDataChannel('x'); await c.setLocalDescription(await c.createOffer())
                await new Promise(r => setTimeout(r, 1500)); return 'open'
            }
            return 'closed'
            """, arguments: ["port": Int(secure)], contentWorld: .page) as? String
        check("a page can't connect directly with WebRTC", direct == "closed", direct ?? "no answer")
        await shot("web-tunnel")
        _ = try? await tunnelled.view?.evaluateJavaScript("fetch('http://127.0.0.1:\(plain)/leak', {mode: 'no-cors'}); location.href = 'http://127.0.0.1:\(plain)/leak'")
        await wait("another server can't be reached around the tunnel") { tunnelled.problem?.contains("Only 127.0.0.1") == true }
        await shot("web-tunnel-elsewhere")
        model.closeSession(far)
        // Nothing answers there. What counts is that the SSH server is asked and not this Mac.
        for host in ["far.corp.example", environment["SNAPSHOT_OWN_ADDRESS"] ?? "192.0.2.10"] {
            guard var item = model.library[far] else { return }
            item.host = host
            item.port = 9443
            model.attempt("") { try model.library.save(item) }
            guard let session = open(far) else { return print("FAILED: session to \(host)") }
            await wait("an unreachable server behind SSH is an error") { isEnded(session, "Couldn't connect") }
            model.closeSession(far)
        }

        let nowhere = save(model, .https, "nowhere", port: 1)
        _ = open(nowhere)
        await wait("says why it can't connect") { if case .ended("Couldn't connect", let why)? = model.others[nowhere]?.phase { !why.isEmpty } else { false } }
        model.closeSession(nowhere)
    }

    /// The password for all servers is never sent where others can read it. These
    /// preferences are only in memory.
    private static func checkDefaultSignIn(_ model: AppModel, port: UInt16) {
        let before = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain(before, forName: UserDefaults.argumentDomain) }
        UserDefaults.standard.setVolatileDomain(before.merging([Setting.defaultUsername.name: "tester", Setting.defaultPasswordSaved.name: true]) { _, new in new }, forName: UserDefaults.argumentDomain)
        try? vault.setPassword("Fake-Default", for: DefaultSignIn.vaultKey)
        var item = Item(new: .https, name: "with-default", host: "127.0.0.1")
        item.port = port
        guard let id = try? model.library.save(item), let saved = model.library[id] else { return print("FAILED: save with-default") }
        check("the default sign-in goes to encrypted pages", (try? model.password(for: saved, username: "tester", encrypted: true)) == "Fake-Default")
        check("but never to others", (try? model.password(for: saved, username: "tester", encrypted: false)) == .some(nil))
    }

    // MARK: Telnet

    private static func walkThroughTelnet(_ model: AppModel, _ shot: (String) async -> Void) async {
        let id = save(model, .telnet, "switch", port: port("SNAPSHOT_NET_PORT"))
        model.connect(id)
        guard let session = model.others[id] as? TelnetSession, let terminal = session.terminal else { return print("FAILED: session") }
        await wait("Telnet asks before it sends the password") { session.offersPassword }
        check("the username was typed", terminal.text.contains("login: tester"))
        await shot("telnet-password")
        session.sendPassword()
        await wait("Telnet signs in") { terminal.text.contains("WELCOME") }
        check("the password isn't on the screen", !terminal.text.contains(secret))
        check("the clipboard is untouched", NSPasteboard.general.string(forType: .string) != "FAKE-CLIPBOARD")
        terminal.type("hello\r")
        await wait("typing reaches the server") { terminal.text.contains("you said: hello") }
        await shot("telnet")
        if let folder { terminal.snapshot(to: folder.appending(path: "telnet-terminal.png")) }
        let before = terminal.text.count
        server("drop")
        await wait("notices the lost connection") { isRetrying(session) }
        await shot("telnet-retrying")
        await wait("comes back without asking again") { session.phase == .connected && terminal.text.dropFirst(before).contains("WELCOME") }
        terminal.type("exit\r")
        await wait("ends properly") { isEnded(session, "Session ended") }
        await waitForLog("logs it", model, ["Connecting to switch", "Connected to switch", "Lost the connection to switch", "Disconnected from switch"])
        model.closeSession(id)

        // Declined: the user types it, and it stays off the screen because the server echoes nothing.
        model.connect(id)
        if let session = model.others[id] as? TelnetSession, let terminal = session.terminal {
            await wait("asks again in a new tab") { session.offersPassword }
            session.declinePassword()
            terminal.type(secret + "\r")
            await wait("a typed password works") { terminal.text.contains("WELCOME") }
        }
        model.closeSession(id)

        let far = save(model, .telnet, "far-switch", port: port("SNAPSHOT_NET_PORT"), own: [.tunnel: jumpServer(model)])
        model.connect(far)
        guard let tunnelled = model.others[far] as? TelnetSession else { return print("FAILED: session through SSH") }
        await passJump(tunnelled.guide)
        await wait("Telnet works through SSH") { tunnelled.offersPassword }
        await shot("telnet-tunnel")
        model.closeSession(far)

        let nowhere = save(model, .telnet, "nowhere", port: 1)
        model.connect(nowhere)
        await wait("says why it can't connect") { if case .ended("Couldn't connect", let why)? = model.others[nowhere]?.phase { why.contains("refused") } else { false } }
        await wait("logs the failure") { logged(model, "Couldn't connect to nowhere") }
        await shot("telnet-refused")
        model.closeSession(nowhere)
    }
}
#endif
