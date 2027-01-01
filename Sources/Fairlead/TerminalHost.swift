import SwiftUI
import AppKit
import SwiftTerm
import FairleadKit

/// A terminal with a process in it, or with a connection that Fairlead makes itself.
///
/// This uses SwiftTerm's plain view instead of its ready-made process view,
/// because that one lets whatever runs in it read and replace the Mac's clipboard
/// (OSC 52). A remote server gets neither.
@MainActor
final class TerminalHost {
    let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 480))
    var onExit: (Int32?) -> Void = { _ in }
    /// Where keys and size changes go if there is no process.
    var remote: (typed: (ArraySlice<UInt8>) -> Void, resized: (_ columns: UInt16, _ rows: UInt16) -> Void)?
    private var process: LocalProcess?
    private var bridge: Bridge?
    private var palette: TerminalPalette?
    private lazy var guardian = Guardian(host: self)

    init() {
        view.terminalDelegate = guardian
        applySettings()
    }

    /// Colors, font, scrollback and the Option key, from the app's settings.
    func applySettings() {
        let font = NSFont.terminal
        if view.font != font { view.font = font }
        show(Style.shared.terminal)
        view.changeScrollback(Setting.terminalScrollback.value)
        view.optionAsMetaKey = Setting.terminalOptionIsMeta.value
    }

    private func show(_ new: TerminalPalette) {
        guard new != palette else { return }
        palette = new
        view.nativeBackgroundColor = NSColor(new.background)
        view.nativeForegroundColor = NSColor(new.foreground)
        view.caretColor = NSColor(new.cursor)
        view.selectedTextBackgroundColor = NSColor(new.selection)
        view.selectedTextForegroundColor = NSColor(new.selectedText)
        view.installColors(new.ansi.map { SwiftTerm.Color(red8: UInt16($0.red), green8: UInt16($0.green), blue8: UInt16($0.blue)) })
    }

    var processID: pid_t? {
        guard let process, process.running, process.shellPid > 1 else { return nil }
        return process.shellPid
    }

    func run(_ program: String, _ arguments: [String], environment: [String: String]) throws {
        stop()
        let bridge = Bridge(host: self)
        let process = LocalProcess(delegate: bridge, dispatchQueue: .main)
        self.bridge = bridge
        self.process = process
        try process.startProcessChecked(executable: program, args: arguments, environment: environment.map { "\($0)=\($1)" }).get()
    }

    /// Ends the process without reporting it.
    func stop() {
        bridge?.host = nil
        bridge = nil
        process?.terminate()
        process = nil
    }

    /// Shows what came from the server.
    func show(_ data: ArraySlice<UInt8>) {
        view.feed(byteArray: data)
        #if DEBUG
        if DebugSnapshot.isRequested { text += String(decoding: data, as: UTF8.self) }
        #endif
    }

    func type(_ text: String) { send(Array(text.utf8)[...]) }

    #if DEBUG
    fileprivate(set) var text = ""
    /// Draws the terminal's own layer, which the window snapshot can't capture properly.
    func snapshot(to url: URL) {
        guard let layer = view.layer, let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width), pixelsHigh: Int(view.bounds.height), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
        layer.render(in: context.cgContext)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
    #endif

    /// What the terminal shows now, small: it is only shown blurred.
    func snapshot() -> NSImage? { picture(scale: min(1, 480 / view.bounds.width)).flatMap(blurredPicture) }

    func picture(scale: CGFloat) -> CGImage? {
        guard let layer = view.layer, view.bounds.width > 10, view.bounds.height > 10 else { return nil }
        let width = Int(view.bounds.width * scale), height = Int(view.bounds.height * scale)
        guard width > 0, height > 0, let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        layer.render(in: context)
        // Drawing the text clears what is under it, so the background goes in last, behind.
        context.setBlendMode(.destinationOver)
        context.setFillColor(view.nativeBackgroundColor.cgColor)
        context.fill(view.bounds)
        return context.makeImage()
    }

    func focus() { view.window?.makeFirstResponder(view) }
    func focusIfFree() { view.window?.takeFocusIfFree(for: view) }

    var size: winsize {
        let size = view.terminalDimensions
        return winsize(ws_row: UInt16(clamping: size.rows), ws_col: UInt16(clamping: size.cols), ws_xpixel: 0, ws_ypixel: 0)
    }

    fileprivate func send(_ data: ArraySlice<UInt8>) { if let remote { remote.typed(data) } else { process?.send(data: data) } }
    fileprivate func resized() {
        var size = size
        if let remote { remote.resized(size.ws_col, size.ws_row) } else { _ = process?.updateWindowSize(&size) }
    }

    /// Between the process and the view. Everything arrives on the main queue.
    private final class Bridge: LocalProcessDelegate, Sendable {
        @MainActor weak var host: TerminalHost?
        @MainActor init(host: TerminalHost) { self.host = host }

        func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
            MainActor.assumeIsolated { host?.onExit(exitCode) }
        }
        func dataReceived(slice: ArraySlice<UInt8>) {
            MainActor.assumeIsolated { host?.show(slice) }
        }
        func getWindowSize() -> winsize { MainActor.assumeIsolated { host?.size ?? winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0) } }
    }

    /// Decides what the program in the terminal may do to the Mac: almost nothing.
    @MainActor
    private final class Guardian: TerminalViewDelegate {
        weak var host: TerminalHost?
        init(host: TerminalHost) { self.host = host }

        func send(source: TerminalView, data: ArraySlice<UInt8>) { host?.send(data) }
        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) { host?.resized() }

        func clipboardCopy(source: TerminalView, content: Data) {}
        func clipboardRead(source: TerminalView) -> Data? { nil }
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func notification(source: TerminalView, title: String, body: String) {}

        /// The server chooses where a link goes, so show the real address first.
        func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
            guard let url = URL(string: request.link), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
                  url.host() != nil, let window = source.window else { return }
            let alert = NSAlert()
            alert.messageText = "Open this link?"
            alert.informativeText = String(url.absoluteString.prefix(500))
            alert.addButton(withTitle: "Open")
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { NSWorkspace.shared.open(url) } }
        }
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    }
}

/// Shows a terminal that lives longer than the tab view around it.
struct TerminalContainer: NSViewRepresentable {
    let host: TerminalHost

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ box: NSView, context: Context) {
        guard host.view.superview !== box else { return }
        box.subviews.forEach { $0.removeFromSuperview() }
        host.view.frame = box.bounds
        host.view.autoresizingMask = [.width, .height]
        box.addSubview(host.view)
        DispatchQueue.main.async { host.focusIfFree() }
    }
}
