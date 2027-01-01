import SwiftUI
import AppKit
import Carbon.HIToolbox
import Metal
import QuartzCore
import FairleadKit

/// One tab with another computer's screen, over VNC or a Mac's screen sharing.
@MainActor @Observable
final class VNCSession: NetSession {
    struct SignIn: Equatable {
        let id = UUID()
        var needsUsername: Bool, wrong: Bool
        /// Why the server said no, in its own words.
        var reason = ""
    }

    private(set) var signIn: SignIn?
    let view = VNCView()
    let isActualSize: Bool, viewOnly: Bool
    /// Of the other screen, for the tab at its actual size.
    private(set) var screenSize = CGSize(width: 1024, height: 768)

    private let savedPassword: () throws -> String?
    private let savePassword: ((_ username: String, _ password: String) throws -> Void)?
    private var link: VNCLink?
    private var usedSavedPassword = false
    /// What was typed, only while the tab is open, so that a dropped session can come back.
    private var typed: (username: String, password: String)?
    private var saves = false

    init(_ place: Place, guide: TunnelGuide?, isActualSize: Bool, viewOnly: Bool, sharesClipboard: Bool,
         savedPassword: @escaping () throws -> String?, savePassword: ((_ username: String, _ password: String) throws -> Void)?) {
        self.isActualSize = isActualSize; self.viewOnly = viewOnly
        self.savedPassword = savedPassword; self.savePassword = savePassword
        super.init(place, guide: guide)
        view.isMac = place.kind == .ard
        view.sharesClipboard = sharesClipboard && !viewOnly
    }

    override func open(_ endpoint: Endpoint) {
        drop()
        let link = VNCLink(to: endpoint, isMac: place.kind == .ard, viewOnly: viewOnly) { [weak self] in self?.handle($0) }
        self.link = link
        view.link = link
    }

    override func drop() {
        signIn = nil
        view.link = nil
        link?.close()
        link = nil
    }

    override func forgetSecrets() { typed = nil; saves = false; usedSavedPassword = false }
    override func picture() -> NSImage? { view.snapshot() }
    override func focusIfFree() { view.window?.takeFocusIfFree(for: view) }
    override var isAsking: Bool { signIn != nil }
    var canSave: Bool { savePassword != nil }

    private func handle(_ event: VNCLink.Event) {
        switch event {
        case .asked(let needsUsername): answer(needsUsername)
        case .connected:
            if saves, let typed { try? savePassword?(typed.username, typed.password) }
            saves = false
            view.connectionReady()
            opened()
        case .changed:
            view.draw()
            if view.pictureSize != .zero, screenSize != view.pictureSize { screenSize = view.pictureSize }
        case .cursor(let cursor): view.show(cursor)
        case .copied(let text): view.receiveClipboard(text)
        case .bell: if view.isInUse { NSSound.beep() }
        case .closed(.signIn(let message)):
            // Never tried again by itself: a wrong password could lock the account.
            let needsUsername = place.kind == .ard || typed?.username.isEmpty == false
            drop()
            typed = nil
            saves = false
            pause(.connecting)
            signIn = SignIn(needsUsername: needsUsername, wrong: true, reason: message)
        case .closed(.unsupported(let message)): finish("Couldn't connect", message)
        case .closed(.lost(let message)): lost(message)
        }
    }

    private func answer(_ needsUsername: Bool) {
        sentPassword = true
        if let typed { link?.signIn(username: typed.username, password: typed.password); return }
        if !usedSavedPassword, !needsUsername || !place.username.isEmpty, let saved = (try? savedPassword()) ?? nil {
            // A session that comes back may use it again, because it worked before.
            if case .reconnecting = phase {} else { usedSavedPassword = true }
            link?.signIn(username: place.username, password: saved)
            return
        }
        sentPassword = false
        pause(.connecting) // someone has to type now, however long that takes
        signIn = SignIn(needsUsername: needsUsername, wrong: false)
    }

    func signIn(username: String, password: String, save: Bool) {
        typed = (username, password)
        saves = save
        signIn = nil
        if let link { link.signIn(username: username, password: password); sentPassword = true } else { connect() } // the last try has ended
    }

    func cancelSignIn() { finish("Not connected", "You cancelled signing in.") }

    override func opened() {
        super.opened()
        usedSavedPassword = false
    }
}

/// The other computer's screen, mouse and keyboard.
final class VNCView: NSView {
    fileprivate(set) var link: VNCLink? { didSet { if link !== oldValue { releaseEverything(oldValue) } } }
    /// A Mac understands Command, other computers get Control instead.
    var isMac = false
    var sharesClipboard = false
    private var seenClipboard = -1

    private let device = MTLCreateSystemDefaultDevice()
    private lazy var queue = device?.makeCommandQueue()
    private var texture: (any MTLTexture)?
    private var metal: CAMetalLayer { layer as! CAMetalLayer }
    private var remoteCursor = NSCursor.arrow { didSet { window?.invalidateCursorRects(for: self) } }
    /// Keys that are down, by the Mac's key code.
    private var pressed: [UInt16: UInt32] = [:]
    private var buttons: UInt8 = 0
    private var scrollRest = CGPoint.zero

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 1024, height: 768))
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }
    required init?(coder: NSCoder) { nil }

    override func makeBackingLayer() -> CALayer {
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false // the picture is copied straight in
        layer.isOpaque = true
        layer.contentsGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        layer.allowsNextDrawableTimeout = true
        return layer
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for (name, action) in [(NSWindow.didBecomeKeyNotification, #selector(windowBecameKey)), (NSWindow.didResignKeyNotification, #selector(windowResignedKey))] {
            NotificationCenter.default.removeObserver(self, name: name, object: nil)
            if let window { NotificationCenter.default.addObserver(self, selector: action, name: name, object: window) }
        }
        draw()
        present()
    }
    @objc private func windowBecameKey() { if window?.firstResponder === self { offerClipboard() } }
    /// Another app or window has the keyboard now, so this view won't hear that a key goes up: the Command of Command-Tab, for example.
    @objc private func windowResignedKey() { releaseKeys(link) }
    var isInUse: Bool { NSApp.isActive && window?.isKeyWindow == true && window?.firstResponder === self }

    // MARK: Picture

    var pictureSize: CGSize { texture.map { CGSize(width: $0.width, height: $0.height) } ?? .zero }

    /// Takes over what has changed, also while the tab is in the background.
    func draw() {
        guard let device, let change = link?.takeChange() else { return }
        let width = Int(change.width), height = Int(change.height)
        if texture?.width != width || texture?.height != height {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
            texture = device.makeTexture(descriptor: d)
            metal.drawableSize = CGSize(width: width, height: height)
        }
        let area = MTLRegionMake2D(Int(change.x), Int(change.y), Int(change.partWidth), Int(change.partHeight))
        change.pixels.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress, bytes.count >= area.size.width * area.size.height * 4 else { return }
            texture?.replace(region: area, mipmapLevel: 0, withBytes: start, bytesPerRow: area.size.width * 4)
        }
        present()
    }

    private func present() {
        guard window != nil, let queue, let texture, let drawable = metal.nextDrawable(), drawable.texture.width == texture.width, drawable.texture.height == texture.height,
              let commands = queue.makeCommandBuffer(), let copy = commands.makeBlitCommandEncoder() else { return }
        copy.copy(from: texture, to: drawable.texture)
        copy.endEncoding()
        commands.present(drawable)
        commands.commit()
    }

    func snapshot() -> NSImage? { texture.flatMap(blurredPicture(of:)) }

    func show(_ cursor: VncCursor) {
        remoteCursor = cursor.width == 0 || cursor.height == 0 ? RDPView.emptyCursor
            : RDPView.cursor(cursor.pixels, Int(cursor.width), Int(cursor.height), Int(cursor.x), Int(cursor.y), scale: 1)
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: link == nil ? .arrow : remoteCursor) }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    /// The picture is centred and keeps its proportions, so part of the view may be empty.
    private func place(_ event: NSEvent) -> (x: UInt32, y: UInt32)? { place(convert(event.locationInWindow, from: nil)) }
    func place(_ point: NSPoint) -> (x: UInt32, y: UInt32)? {
        let size = pictureSize
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        func clamp(_ v: CGFloat, _ limit: CGFloat) -> UInt32 { UInt32(min(max(v, 0), limit - 1)) }
        return (clamp((point.x - (bounds.width - size.width * scale) / 2) / scale, size.width), clamp((point.y - (bounds.height - size.height * scale) / 2) / scale, size.height))
    }

    private func press(_ event: NSEvent, _ button: UInt8, _ down: Bool) {
        if down {
            window?.makeFirstResponder(self)
            offerClipboard()
        }
        guard let p = place(event) else { return }
        buttons = down ? buttons | button : buttons & ~button
        link?.pointer(p.x, p.y, buttons: buttons)
    }

    override func mouseMoved(with event: NSEvent) { if let p = place(event) { link?.pointer(p.x, p.y, buttons: buttons) } }
    override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func rightMouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func otherMouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseDown(with event: NSEvent) { press(event, 1, true) }
    override func mouseUp(with event: NSEvent) { press(event, 1, false) }
    override func rightMouseDown(with event: NSEvent) { press(event, 4, true) }
    override func rightMouseUp(with event: NSEvent) { press(event, 4, false) }
    override func otherMouseDown(with event: NSEvent) { press(event, 2, true) }
    override func otherMouseUp(with event: NSEvent) { press(event, 2, false) }

    override func scrollWheel(with event: NSEvent) {
        guard let p = place(event) else { return }
        // The protocol only knows clicks of a wheel. Trackpads report points, of which ten feel like one.
        let factor: CGFloat = event.hasPreciseScrollingDeltas ? 0.1 : 1
        scrollRest.x += event.scrollingDeltaX * factor
        scrollRest.y += event.scrollingDeltaY * factor
        func turn(_ rest: inout CGFloat, _ more: UInt8, _ less: UInt8) {
            for _ in 0..<min(Int(abs(rest)), 20) {
                link?.pointer(p.x, p.y, buttons: buttons | (rest > 0 ? more : less))
                link?.pointer(p.x, p.y, buttons: buttons)
            }
            rest = rest.truncatingRemainder(dividingBy: 1)
        }
        turn(&scrollRest.y, 8, 16)
        turn(&scrollRest.x, 32, 64)
    }

    // MARK: Keyboard

    override func resignFirstResponder() -> Bool { releaseEverything(link); return true }

    /// Nothing may stay pressed on the other computer after switching away.
    private func releaseEverything(_ link: VNCLink?) {
        releaseKeys(link)
        buttons = 0
    }

    private func releaseKeys(_ link: VNCLink?) {
        for key in pressed.values { link?.key(key, down: false) }
        pressed = [:]
    }

    private static let leftOption: UInt = 0x20 // of the device-dependent flags

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags
        if !isMac, flags.contains(.command) { return } // it would open a menu there
        // The left Option key is Alt over there. The right one makes characters, as on a Mac.
        let isPlain = flags.contains(.control) || flags.contains(.command) || flags.rawValue & Self.leftOption != 0
        let characters = isPlain ? event.characters(byApplyingModifiers: flags.intersection([.shift, .capsLock])) : event.characters
        guard let key = Keysym.forKey(event.keyCode, characters: characters ?? "") else { return }
        if !event.isARepeat { offerClipboard() }
        link?.key(key, down: true)
        // macOS doesn't say when a key goes up while Command is down.
        if flags.contains(.command) { link?.key(key, down: false) } else { pressed[event.keyCode] = key }
    }

    override func keyUp(with event: NSEvent) { if let key = pressed.removeValue(forKey: event.keyCode) { link?.key(key, down: false) } }

    override func flagsChanged(with event: NSEvent) {
        let flag: NSEvent.ModifierFlags, key: UInt32
        switch Int(event.keyCode) {
        case kVK_Shift: (flag, key) = (.shift, Keysym.shift)
        case kVK_RightShift: (flag, key) = (.shift, Keysym.shift + 1)
        case kVK_Control: (flag, key) = (.control, Keysym.control)
        case kVK_RightControl: (flag, key) = (.control, Keysym.control + 1)
        case kVK_Option: (flag, key) = (.option, isMac ? Keysym.modeSwitch : Keysym.alt)
        case kVK_Command, kVK_RightCommand:
            guard isMac else { return }
            (flag, key) = (.command, Keysym.alt)
        default: return
        }
        // With both shift keys down, the flag stays set when one goes up.
        let down = event.modifierFlags.contains(flag) && pressed[event.keyCode] == nil
        pressed[event.keyCode] = down ? key : nil
        link?.key(key, down: down)
    }

    func type(_ keys: [UInt32]) {
        keys.forEach { link?.key($0, down: true) }
        keys.reversed().forEach { link?.key($0, down: false) }
    }

    /// The Edit menu's shortcuts: the same on a Mac, Control plus the key elsewhere.
    private func shortcut(_ letter: Unicode.Scalar) {
        let modifier = isMac ? Keysym.alt : Keysym.control
        // The user holds Command, which is down over there already.
        type((pressed.values.contains(modifier) ? [] : [modifier]) + [letter.value])
    }
    @objc func copy(_ sender: Any?) { shortcut("c") }
    @objc func paste(_ sender: Any?) { offerClipboard(); shortcut("v") }
    @objc func cut(_ sender: Any?) { shortcut("x") }
    @objc func undo(_ sender: Any?) { shortcut("z") }
    @objc func redo(_ sender: Any?) { if isMac { type([Keysym.shift, Keysym.alt, 0x7A]) } else { shortcut("y") } }
    override func selectAll(_ sender: Any?) { shortcut("a") }

    // MARK: Clipboard

    /// Gives the other computer the Mac's text when the user turns to it, as for RDP.
    private func offerClipboard() {
        let board = NSPasteboard.general
        guard sharesClipboard, isInUse, let link, board.changeCount != seenClipboard else { return }
        seenClipboard = board.changeCount
        if let text = board.shareableText { link.copy(text) }
    }

    func connectionReady() { seenClipboard = -1 }

    /// Only for the screen the user is working in, so that others can't replace the clipboard.
    func receiveClipboard(_ text: String) {
        guard sharesClipboard, isInUse, !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        seenClipboard = NSPasteboard.general.changeCount
    }

    #if DEBUG
    /// What the graphics card has, as 0x00RRGGBB.
    func pixel(_ x: Int, _ y: Int) -> UInt32? {
        guard let texture, x < texture.width, y < texture.height else { return nil }
        var pixel: UInt32 = 0
        texture.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        return pixel & 0xFFFFFF
    }

    /// The whole picture, for DebugSnapshot: a window's own drawing leaves it black.
    func picture() -> CGImage? {
        guard let texture else { return nil }
        var pixels = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
        texture.getBytes(&pixels, bytesPerRow: texture.width * 4, from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        guard let data = CGDataProvider(data: Data(pixels) as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: texture.width, height: texture.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: texture.width * 4, space: space,
                       bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)], provider: data, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
    #endif
}

struct VNCSessionView: View {
    let session: VNCSession
    @Environment(\.colorScheme) private var windowScheme

    var body: some View {
        VNCContainer(view: session.view, actualSize: session.isActualSize ? session.screenSize : nil)
            .overlay {
                if let signIn = session.signIn {
                    NetSignInPrompt(place: session.place, wrong: signIn.wrong, reason: signIn.reason, canSave: session.canSave, wantsUsername: signIn.needsUsername,
                                    onSignIn: { session.signIn(username: $0, password: $1, save: $2) }, onCancel: { session.cancelSignIn() })
                        .id(signIn.id).environment(\.colorScheme, windowScheme)
                }
            }
    }
}

/// Fits the screen into the tab, or shows it at its actual size with scroll bars.
private struct VNCContainer: NSViewRepresentable {
    let view: VNCView, actualSize: CGSize?

    func makeNSView(context: Context) -> NSView {
        guard actualSize != nil else { return NSView() }
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        // Always there, because the wheel belongs to the other computer.
        scroll.scrollerStyle = .legacy
        scroll.autohidesScrollers = true
        scroll.backgroundColor = .black
        return scroll
    }

    func updateNSView(_ box: NSView, context: Context) {
        if let scroll = box as? NSScrollView, let actualSize {
            if scroll.documentView !== view { view.autoresizingMask = []; scroll.documentView = view }
            if view.frame.size != actualSize { view.setFrameSize(actualSize) }
        } else if view.superview !== box {
            view.frame = box.bounds
            view.autoresizingMask = [.width, .height]
            box.addSubview(view)
        } else { return }
        DispatchQueue.main.async { view.window?.takeFocusIfFree(for: view) }
    }
}

extension NSPasteboard {
    /// The text on the clipboard, unless it is only the names of copied files or a
    /// password manager marked it. Those are never passed on by themselves.
    var shareableText: String? {
        let secret = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "com.agilebits.onepassword"].map { PasteboardType($0) }
        guard availableType(from: [.fileURL]) == nil, availableType(from: secret) == nil else { return nil }
        return string(forType: .string)
    }
}
