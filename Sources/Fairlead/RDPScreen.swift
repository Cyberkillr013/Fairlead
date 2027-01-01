import SwiftUI
import AppKit
import Carbon.HIToolbox
import Metal
import QuartzCore
import FairleadKit

/// The remote desktop's picture, mouse and keyboard.
@MainActor
final class RDPScreen {
    struct Size: Equatable { var width: UInt32, height: UInt32, scale: UInt32 }

    let view = RDPView()
    var onResize: (Size) -> Void = { _ in }
    private var requested: Size?
    private var fixed: Size?, scalesOnly = false

    init() {
        view.onLayout = { [weak self] in self?.layoutChanged() }
    }

    /// - Parameter value: of `Field.resolution`.
    func setResolution(_ value: String) {
        let parts = value.split(separator: "x").compactMap { UInt32($0) }
        if parts.count == 2 { fixed = Size(width: parts[0] & ~1, height: parts[1], scale: 100) }
        scalesOnly = value == "smart"
    }

    /// The desktop that fits this view exactly, sharp on a Retina display.
    var wantedSize: Size {
        if let fixed { return fixed }
        if scalesOnly, let requested { return requested } // keeps the first size and scales the picture
        let scale = view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let bounds = view.bounds.width > 100 && view.bounds.height > 100 ? view.bounds.size : NSSize(width: 1280, height: 800)
        func clamp(_ v: CGFloat) -> UInt32 { UInt32(min(max(v * scale, 200), 8192)) }
        return Size(width: clamp(bounds.width) & ~1, height: clamp(bounds.height), scale: UInt32(scale * 100))
    }

    func attach(_ connection: RDPConnection) {
        view.connection = connection
        requested = wantedSize
    }

    func detach() { view.connection = nil }
    func refresh() { view.draw() }
    /// Never takes the keyboard away from anything: a session that comes back by itself
    /// must not catch what the user is typing somewhere else.
    func focusIfFree() { view.window?.takeFocusIfFree(for: view) }

    func show(_ cursor: RDPCursor) {
        view.remoteCursor = switch cursor {
        case .standard: .arrow
        case .hidden: RDPView.emptyCursor
        case .image(let pixels, let width, let height, let x, let y): RDPView.cursor(pixels, width, height, x, y, scale: view.window?.backingScaleFactor ?? 2)
        }
    }

    /// Follows the window while it is being dragged. The connection sends the newest size as
    /// often as Windows can take it, and the last picture is stretched in between.
    private func layoutChanged() {
        guard view.connection != nil, view.window != nil, view.bounds.width > 100, view.bounds.height > 100 else { return }
        let size = wantedSize
        guard size != requested else { return }
        requested = size
        if fixed == nil, !scalesOnly { view.stretchForNow() }
        onResize(size)
    }
}

final class RDPView: NSView {
    var connection: RDPConnection? { didSet { if connection !== oldValue { releaseEverything(oldValue); connection?.picture.markAllChanged() } } }
    var onLayout: () -> Void = {}
    var sharesClipboard = false
    var lastInput = Date.now
    /// Files over the desktop: whether to show it, and what to do with dropped or pasted ones.
    var onDrag: (Bool) -> Void = { _ in }
    var onFiles: ([URL], NSPoint?) -> Bool = { _, _ in false }
    /// While the server fetches files, new text on the clipboard would take their place.
    var isSendingFiles: () -> Bool = { false }
    var awaitsPaste: () -> Bool = { false }
    private var seenClipboard = -1
    var remoteCursor = NSCursor.arrow { didSet { window?.invalidateCursorRects(for: self) } }

    private let device = MTLCreateSystemDefaultDevice()
    private lazy var queue = device?.makeCommandQueue()
    private var texture: (any MTLTexture)?
    private var metal: CAMetalLayer { layer as! CAMetalLayer }
    private var pressed: Set<UInt16> = []
    private var scrollRest = CGPoint.zero

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 1280, height: 800))
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { nil }

    override func makeBackingLayer() -> CALayer {
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false // the picture is copied straight in
        layer.isOpaque = true // the fourth byte isn't transparency
        layer.contentsGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        layer.allowsNextDrawableTimeout = true
        return layer
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func layout() { super.layout(); onLayout(); fitPicture() }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); onLayout(); fitPicture() }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for (name, action) in [(NSWindow.didBecomeKeyNotification, #selector(windowBecameKey)), (NSWindow.didResignKeyNotification, #selector(windowResignedKey))] {
            NotificationCenter.default.removeObserver(self, name: name, object: nil)
            if let window { NotificationCenter.default.addObserver(self, selector: action, name: name, object: window) }
        }
        connection?.picture.markAllChanged()
        draw()
    }

    @objc private func windowBecameKey() { if window?.firstResponder === self { offerClipboard() } }
    /// Another app or window has the keyboard now, so this view won't hear that a key goes up: the Command of Command-Tab, for example.
    @objc private func windowResignedKey() { releaseEverything(connection) }

    // MARK: Picture

    private var stretchUntil = ContinuousClock.now
    private var settle: Task<Void, Never>?, lookAgain: Task<Void, Never>?

    /// The server is about to send a picture that fits. Until then the old one fills the view.
    fileprivate func stretchForNow() {
        guard connection?.canResize == true else { return }
        stretchUntil = .now + .milliseconds(1500)
        settle?.cancel()
        settle = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1550))
            if !Task.isCancelled { self?.fitPicture() } // a server that didn't follow after all
        }
    }

    private func fitPicture() {
        guard let texture else { return }
        let scale = window?.backingScaleFactor ?? 2
        let off = max(abs(bounds.width * scale - CGFloat(texture.width)), abs(bounds.height * scale - CGFloat(texture.height)))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metal.contentsScale = scale
        // Pixel for pixel where it fits. Widths are even, so one column may stay black.
        metal.contentsGravity = off < 2 ? .topLeft : ContinuousClock.now < stretchUntil ? .resize : .resizeAspect
        CATransaction.commit()
    }

    func draw() {
        guard let device, let queue, let picture = connection?.picture, window != nil else { return }
        var changed = false
        let wait = picture.takeChanges { size, area, start, stride in
            // A server chooses the size, and too large a texture would end the whole app.
            guard (1...RDPConnection.maxSide).contains(size.width), (1...RDPConnection.maxSide).contains(size.height) else { return }
            if texture?.width != size.width || texture?.height != size.height {
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: size.width, height: size.height, mipmapped: false)
                texture = device.makeTexture(descriptor: d)
                metal.drawableSize = CGSize(width: size.width, height: size.height)
            }
            texture?.replace(region: MTLRegionMake2D(area.x, area.y, area.width, area.height), mipmapLevel: 0, withBytes: start, bytesPerRow: stride)
            changed = true
        }
        if let wait, lookAgain == nil {
            lookAgain = Task { [weak self] in
                try? await Task.sleep(for: wait)
                self?.lookAgain = nil
                self?.draw()
            }
        }
        if changed { fitPicture() }
        guard changed, let texture, let drawable = metal.nextDrawable(), drawable.texture.width == texture.width, drawable.texture.height == texture.height,
              let commands = queue.makeCommandBuffer(), let copy = commands.makeBlitCommandEncoder() else { return }
        copy.copy(from: texture, to: drawable.texture)
        copy.endEncoding()
        commands.present(drawable)
        commands.commit()
    }

    static let emptyCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)

    static func cursor(_ pixels: Data, _ width: Int, _ height: Int, _ x: Int, _ y: Int, scale: CGFloat) -> NSCursor {
        guard width > 0, height > 0, pixels.count >= width * height * 4, let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.first.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return .arrow }
        let size = NSSize(width: CGFloat(width) / scale, height: CGFloat(height) / scale)
        return NSCursor(image: NSImage(cgImage: image, size: size), hotSpot: NSPoint(x: CGFloat(x) / scale, y: CGFloat(y) / scale))
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: connection == nil ? .arrow : remoteCursor) }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    /// The desktop is centred and keeps its proportions, so part of the view may be empty.
    private func place(_ event: NSEvent) -> (x: UInt32, y: UInt32)? { place(convert(event.locationInWindow, from: nil)) }
    private func place(_ point: NSPoint) -> (x: UInt32, y: UInt32)? {
        guard let size = connection?.picture.size, size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return nil }
        func clamp(_ v: CGFloat, _ limit: Int) -> UInt32 { UInt32(min(max(v, 0), CGFloat(limit - 1))) }
        if metal.contentsGravity == .resize {
            return (clamp(point.x / bounds.width * CGFloat(size.width), size.width), clamp(point.y / bounds.height * CGFloat(size.height), size.height))
        }
        let scale = min(bounds.width / CGFloat(size.width), bounds.height / CGFloat(size.height))
        let left = (bounds.width - CGFloat(size.width) * scale) / 2, top = (bounds.height - CGFloat(size.height) * scale) / 2
        return (clamp((point.x - left) / scale, size.width), clamp((point.y - top) / scale, size.height))
    }

    private func press(_ event: NSEvent, _ button: RDPConnection.Button, _ down: Bool) {
        lastInput = .now
        if down {
            window?.makeFirstResponder(self)
            offerClipboard()
        }
        if let p = place(event) { connection?.button(button, down: down, p.x, p.y) }
    }
    private func other(_ event: NSEvent) -> RDPConnection.Button { event.buttonNumber == 3 ? .back : event.buttonNumber == 4 ? .forward : .middle }

    override func mouseMoved(with event: NSEvent) { lastInput = .now; if let p = place(event) { connection?.move(p.x, p.y) } }
    override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func rightMouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func otherMouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseDown(with event: NSEvent) { press(event, .left, true) }
    override func mouseUp(with event: NSEvent) { press(event, .left, false) }
    override func rightMouseDown(with event: NSEvent) { press(event, .right, true) }
    override func rightMouseUp(with event: NSEvent) { press(event, .right, false) }
    override func otherMouseDown(with event: NSEvent) { press(event, other(event), true) }
    override func otherMouseUp(with event: NSEvent) { press(event, other(event), false) }

    override func scrollWheel(with event: NSEvent) {
        // A wheel notch is 120. Trackpads report points, of which about ten feel like a line.
        let factor: CGFloat = event.hasPreciseScrollingDeltas ? 4 : 120
        scrollRest.x += event.scrollingDeltaX * factor
        scrollRest.y += event.scrollingDeltaY * factor
        let x = Int32(scrollRest.x), y = Int32(scrollRest.y)
        guard x != 0 || y != 0 else { return }
        scrollRest.x -= CGFloat(x)
        scrollRest.y -= CGFloat(y)
        connection?.scroll(vertical: y, horizontal: -x)
    }

    // MARK: Keyboard

    /// Sends Command as the Windows key and passes on more shortcuts. Otherwise the
    /// usual Command shortcuts (copy, paste, …) become Control on the server.
    var sendsKeyCombinations = false
    private static let control: UInt16 = 0x1D

    override func becomeFirstResponder() -> Bool {
        connection?.focus(capsLock: NSEvent.modifierFlags.contains(.capsLock))
        return true
    }
    override func resignFirstResponder() -> Bool { releaseEverything(connection); return true }

    /// Nothing may stay pressed on the server after switching away.
    private func releaseEverything(_ connection: RDPConnection?) {
        for code in pressed { connection?.key(code, down: false) }
        pressed = []
    }

    private func send(_ code: UInt16, down: Bool, isRepeat: Bool = false) {
        guard code != 0 else { return }
        lastInput = .now
        if down { pressed.insert(code) } else { pressed.remove(code) }
        connection?.key(code, down: down, isRepeat: isRepeat)
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags
        // Option makes characters on a Mac ("@" or "{" on many keyboards) that sit
        // elsewhere on a Windows keyboard. Send the character itself.
        if flags.contains(.option), !flags.contains(.command), !flags.contains(.control), let text = event.characters, !text.isEmpty,
           text != event.charactersIgnoringModifiers, text.unicodeScalars.allSatisfy({ $0.value >= 0x20 && !(0xF700...0xF8FF).contains($0.value) }) {
            let held = pressed.intersection([0x38, 0x138]) // Alt, or the server would see Alt+character
            held.forEach { connection?.key($0, down: false) }
            connection?.type(text)
            held.forEach { connection?.key($0, down: true) }
            return
        }
        if !event.isARepeat { offerClipboard() }
        send(RDPConnection.scancode(forMacKey: event.keyCode), down: true, isRepeat: event.isARepeat)
    }

    override func keyUp(with event: NSEvent) {
        let code = RDPConnection.scancode(forMacKey: event.keyCode)
        if pressed.contains(code) { send(code, down: false) }
    }

    override func flagsChanged(with event: NSEvent) {
        let flag: NSEvent.ModifierFlags
        switch Int(event.keyCode) {
        case kVK_Shift, kVK_RightShift: flag = .shift
        case kVK_Control, kVK_RightControl: flag = .control
        case kVK_Option, kVK_RightOption: flag = .option
        case kVK_Command, kVK_RightCommand:
            guard sendsKeyCombinations else { return }
            flag = .command
        case kVK_CapsLock:
            connection?.focus(capsLock: event.modifierFlags.contains(.capsLock))
            return
        default: return
        }
        let code = RDPConnection.scancode(forMacKey: event.keyCode)
        // With both shift keys down, the flag stays set when one goes up.
        send(code, down: event.modifierFlags.contains(flag) && !pressed.contains(code))
    }

    /// The Edit menu's shortcuts, as Control plus the same key.
    private func controlShortcut(_ key: Int) {
        let code = RDPConnection.scancode(forMacKey: UInt16(key))
        connection?.key(Self.control, down: true)
        connection?.key(code, down: true)
        connection?.key(code, down: false)
        connection?.key(Self.control, down: false)
    }
    @objc func copy(_ sender: Any?) { controlShortcut(kVK_ANSI_C) }
    @objc func paste(_ sender: Any?) {
        // Files go only on an explicit paste or drop, never just because they were copied.
        if awaitsPaste() { return controlShortcut(kVK_ANSI_V) }
        let copied = Self.files(on: .general)
        if !copied.isEmpty, isInUse, onFiles(copied, nil) { return }
        offerClipboard()
        controlShortcut(kVK_ANSI_V)
    }
    @objc func cut(_ sender: Any?) { controlShortcut(kVK_ANSI_X) }
    @objc func undo(_ sender: Any?) { controlShortcut(kVK_ANSI_Z) }
    @objc func redo(_ sender: Any?) { controlShortcut(kVK_ANSI_Y) }
    override func selectAll(_ sender: Any?) { controlShortcut(kVK_ANSI_A) }

    /// The picture as it is now, small: it is only shown blurred.
    func snapshot() -> NSImage? {
        texture.flatMap(blurredPicture(of:))
    }

    #if DEBUG
    /// Of the picture on the screen, the view in pixels, and whether it is stretched.
    var shown: (width: Int, height: Int, fits: Bool) {
        (texture?.width ?? 0, texture?.height ?? 0, metal.contentsGravity == .topLeft)
    }
    /// The test desktop has no pure black in these places.
    var hasBlackCorner: Bool {
        guard let texture, texture.width > 8, texture.height > 8 else { return false }
        return [(2, 2), (texture.width / 2, 4), (2, texture.height / 2)].contains { x, y in
            var pixel: UInt32 = 0
            texture.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
            return pixel & 0xFFFFFF == 0
        }
    }
    var pictureSize: (width: Int, height: Int) { connection?.picture.size ?? (0, 0) }

    /// What the graphics card has, which is what the screen shows.
    func savePicture(to url: URL) {
        guard let texture else { return print("FAILED: nothing was drawn") }
        var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
        texture.getBytes(&bytes, bytesPerRow: texture.width * 4, from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(width: texture.width, height: texture.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: texture.width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return }
        try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: url)
    }

    func testInput() {
        connection?.move(100, 120)
        connection?.button(.left, down: true, 100, 120)
        connection?.button(.left, down: false, 100, 120)
        controlShortcut(kVK_ANSI_C)
        connection?.type("é€")
        send(Self.control, down: true)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        print(window != nil && pressed.isEmpty ? "ok: no key stays down in another app" : "FAILED: a key stays down")
    }
    #endif

    // MARK: Files

    private static func files(on board: NSPasteboard) -> [URL] {
        board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }
    var takesFiles: () -> Bool = { false }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard takesFiles(), sender.draggingSourceOperationMask.contains(.copy) else { return [] }
        onDrag(true)
        return .copy
    }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        takesFiles() && sender.draggingSourceOperationMask.contains(.copy) ? .copy : []
    }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) { onDrag(false) }
    override func draggingEnded(_ sender: any NSDraggingInfo) { onDrag(false) }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onDrag(false)
        window?.makeFirstResponder(self)
        return onFiles(Self.files(on: sender.draggingPasteboard), convert(sender.draggingLocation, from: nil))
    }

    /// The server knows the files now. Clicks where they were dropped, so that the folder
    /// there is the one in use, and pastes.
    func pasteFiles(at point: NSPoint?) {
        if let point, let p = place(point) {
            connection?.move(p.x, p.y)
            connection?.button(.left, down: true, p.x, p.y)
            connection?.button(.left, down: false, p.x, p.y)
        }
        controlShortcut(kVK_ANSI_V)
    }

    // MARK: Clipboard

    private var isInUse: Bool { NSApp.isActive && window?.isKeyWindow == true && window?.firstResponder === self }

    /// Gives the server what is on the Mac's clipboard when the user turns to this
    /// desktop, not whenever something is copied elsewhere.
    @objc func offerClipboard() {
        let board = NSPasteboard.general
        guard sharesClipboard, isInUse, !isSendingFiles(), let connection, board.changeCount != seenClipboard else { return }
        // The text that comes with copied files is only their names.
        guard board.availableType(from: [.fileURL]) == nil else { return }
        seenClipboard = board.changeCount
        guard let text = board.shareableText else { return }
        connection.setClipboard(text)
    }

    /// A new connection knows nothing of the clipboard yet.
    func connectionReady() { seenClipboard = -1 }

    /// Only for the desktop the user is working in, so that others can't replace the clipboard.
    func receiveClipboard(_ text: String) {
        guard sharesClipboard, isInUse, !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        seenClipboard = NSPasteboard.general.changeCount
    }

    func sendControlAltDelete() {
        let keys: [UInt16] = [Self.control, 0x38, 0x153]
        keys.forEach { connection?.key($0, down: true) }
        keys.reversed().forEach { connection?.key($0, down: false) }
    }
}

/// What a texture shows, small and blurred.
func blurredPicture(of texture: any MTLTexture) -> NSImage? {
    guard texture.width > 0, texture.height > 0 else { return nil }
    let step = max(1, max(texture.width, texture.height) / 480), width = texture.width / step, height = texture.height / step
    var row = [UInt32](repeating: 0, count: texture.width), small = [UInt32](repeating: 0, count: width * height)
    guard width > 0, height > 0 else { return nil }
    for y in 0..<height {
        texture.getBytes(&row, bytesPerRow: texture.width * 4, from: MTLRegionMake2D(0, y * step, texture.width, 1), mipmapLevel: 0)
        for x in 0..<width { small[y * width + x] = row[x * step] }
    }
    guard let provider = CGDataProvider(data: small.withUnsafeBytes { Data($0) } as CFData),
          let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                              provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
    return blurredPicture(image)
}

struct RDPContainer: NSViewRepresentable {
    let screen: RDPScreen

    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ box: NSView, context: Context) {
        guard screen.view.superview !== box else { return }
        box.subviews.forEach { $0.removeFromSuperview() }
        screen.view.frame = box.bounds
        screen.view.autoresizingMask = [.width, .height]
        box.addSubview(screen.view)
        DispatchQueue.main.async { self.screen.focusIfFree() }
    }
}

/// The Windows keyboard layout that matches the Mac's, so keys land where they're printed.
enum KeyboardLayout {
    private static let known: [(String, UInt32)] = [
        ("USInternational", 0x20409), ("ABC-AZERTY", 0x40C), ("ABC-QWERTZ", 0x407), ("US", 0x409), ("ABC", 0x409),
        ("Australian", 0x409), ("British", 0x809), ("Irish", 0x1809), ("Canadian", 0x1009), ("Dutch", 0x413), ("Belgian", 0x813),
        ("SwissFrench", 0x100C), ("SwissGerman", 0x807), ("Austrian", 0xC07), ("German", 0x407), ("French", 0x40C),
        ("Italian", 0x410), ("Spanish", 0x40A), ("Portuguese", 0x816), ("Brazilian", 0x416), ("Danish", 0x406), ("Norwegian", 0x414),
        ("Swedish", 0x41D), ("Finnish", 0x40B), ("Polish", 0x415), ("Czech", 0x405), ("Hungarian", 0x40E), ("Turkish", 0x41F),
    ]

    @MainActor static var current: UInt32 {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return 0x409 }
        let id = (Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String).split(separator: ".").last.map(String.init) ?? ""
        return known.first { id.hasPrefix($0.0) }?.1 ?? 0x409
    }
}
