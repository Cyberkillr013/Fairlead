import Foundation
import FairleadRDP

/// Everything one RDP connection needs. All sharing is off unless asked for.
public struct RDPOptions: Sendable {
    public var host: String, port: UInt16
    public var username = "", domain = ""
    public var width: UInt32 = 1280, height: UInt32 = 800, scalePercent: UInt32 = 100
    public var keyboardLayout: UInt32 = 0
    public var timeoutSeconds: UInt32 = 30
    /// Security exceptions, per connection.
    public var allowWithoutNLA = false, allowTLS10 = false
    /// Stronger than the defaults. A server that can't do it is refused.
    public var requiresTLS13 = false, restrictedAdmin = false
    public var playsSound = false, sharesPrinters = false, sharesSmartCards = false
    public var playsSoundOnServer = false, sharesMicrophone = false, sharesClipboard = false
    /// 0 high, 1 medium, 2 by connection speed.
    public var soundQuality: UInt32 = 2
    public var colorDepth: UInt32 = 32, networkType: UInt32 = 6
    public var showsWallpaper = true, showsThemes = true, smoothsFonts = true, cachesBitmaps = true
    public var composesDesktop = false, dragsWindows = false, animatesMenus = false
    public var isAdminSession = false
    public var loadBalanceInfo = "", startProgram = "", startFolder = ""
    /// A Unix socket that leads to the server. Host and port stay those of the server.
    public var socket: String?

    public init(host: String, port: UInt16) { self.host = host; self.port = port }
}

/// Why a connection ended.
public struct RDPProblem: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case cancelled, certificateRefused, signIn, lost, endedByServer, other }
    public let kind: Kind, message: String
}

public enum RDPCursor: @unchecked Sendable {
    case standard, hidden
    /// Straight BGRA pixels.
    case image(pixels: Data, width: Int, height: Int, hotspotX: Int, hotspotY: Int)
}

/// A server's certificate, before anything else is trusted or sent.
public struct RDPCertificateQuestion: Sendable {
    public let host: String, port: UInt16
    public let der: Data
    public let flags: UInt32
}

/// What happens in a connection. Called on the connection's own thread.
public struct RDPEvents: Sendable {
    /// Must return `true` to accept the certificate, for this connection only.
    public var certificate: @Sendable (RDPCertificateQuestion) async -> Bool
    public var signingIn: @Sendable () -> Void
    public var connected: @Sendable () -> Void
    /// Always the last event, exactly once.
    public var closed: @Sendable (RDPProblem) -> Void
    /// The picture changed; read it from `RDPConnection.picture`.
    public var pictureChanged: @Sendable () -> Void
    public var cursor: @Sendable (RDPCursor) -> Void
    /// The server's clipboard has new text.
    public var clipboard: @Sendable (String) -> Void
    /// Whether the server took the files that were offered last.
    public var filesOffered: @Sendable (Bool) -> Void

    public init(certificate: @escaping @Sendable (RDPCertificateQuestion) async -> Bool, signingIn: @escaping @Sendable () -> Void,
                connected: @escaping @Sendable () -> Void, closed: @escaping @Sendable (RDPProblem) -> Void,
                pictureChanged: @escaping @Sendable () -> Void, cursor: @escaping @Sendable (RDPCursor) -> Void,
                clipboard: @escaping @Sendable (String) -> Void = { _ in }, filesOffered: @escaping @Sendable (Bool) -> Void = { _ in }) {
        self.certificate = certificate; self.signingIn = signingIn; self.connected = connected
        self.closed = closed; self.pictureChanged = pictureChanged; self.cursor = cursor; self.clipboard = clipboard; self.filesOffered = filesOffered
    }
}

/// A copy of the remote desktop that the screen can read while the connection writes.
public final class RDPPicture: @unchecked Sendable {
    private let lock = NSLock()
    private var pixels: UnsafeMutableRawPointer?
    private var width = 0, height = 0
    /// What changed since the screen last looked, or `nil`.
    private var dirty: (x: Int, y: Int, right: Int, bottom: Int)?
    /// After a new size the server paints piece by piece. Until all of it is there, or this
    /// time has passed, the screen keeps the old picture instead of showing black parts.
    private var holdUntil: ContinuousClock.Instant?
    private static let longestHold = Duration.milliseconds(500)

    public init() {}
    deinit { free(pixels) }

    /// Returns whether the screen has to be told; not if it hasn't looked since the last time.
    func update(_ f: fairlead_rdp_frame) -> Bool {
        lock.withLock {
            let w = Int(f.width), h = Int(f.height)
            var area = (x: Int(f.dirty_x), y: Int(f.dirty_y), right: Int(f.dirty_x + f.dirty_width), bottom: Int(f.dirty_y + f.dirty_height))
            if w != width || h != height || pixels == nil {
                free(pixels)
                pixels = calloc(h, w * 4)
                (width, height) = pixels == nil ? (0, 0) : (w, h)
                area = (0, 0, w, h)
                dirty = nil
                holdUntil = .now + Self.longestHold
            }
            let released = f.complete && holdUntil != nil
            if f.complete { holdUntil = nil }
            guard let pixels, let source = f.pixels, area.right <= w, area.bottom <= h, area.x < area.right else { return false }
            for y in area.y..<area.bottom {
                memcpy(pixels + (y * w + area.x) * 4, source + y * Int(f.stride) + area.x * 4, (area.right - area.x) * 4)
            }
            let wasClean = dirty == nil
            dirty = dirty.map { (min($0.x, area.x), min($0.y, area.y), max($0.right, area.right), max($0.bottom, area.bottom)) } ?? area
            return wasClean || released
        }
    }

    /// Gives the changed area to `body` and marks it as seen. Returns how long to wait
    /// before looking again if a new picture isn't complete yet.
    @discardableResult
    public func takeChanges(_ body: (_ size: (width: Int, height: Int), _ area: (x: Int, y: Int, width: Int, height: Int), _ start: UnsafeRawPointer, _ stride: Int) -> Void) -> Duration? {
        lock.withLock {
            guard let area = dirty, let pixels else { return nil }
            if let holdUntil {
                let left = ContinuousClock.now.duration(to: holdUntil)
                if left > .zero { return left }
                self.holdUntil = nil
            }
            dirty = nil
            body((width, height), (area.x, area.y, area.right - area.x, area.bottom - area.y), pixels + (area.y * width + area.x) * 4, width * 4)
            return nil
        }
    }

    public func markAllChanged() { lock.withLock { if pixels != nil { dirty = (0, 0, width, height) } } }
    public var size: (width: Int, height: Int) { lock.withLock { (width, height) } }
}

/// One attempt to connect to a remote desktop, through the C wrapper.
public final class RDPConnection: @unchecked Sendable {
    /// The largest desktop, per side, in pixels.
    public static let maxSide = Int(FAIRLEAD_RDP_MAX_SIDE)
    public var picture: RDPPicture { receiver.picture }
    private var rdp: OpaquePointer?
    private let receiver: Receiver
    private var gate: Gate { receiver.gate }
    private var offered: Offered { receiver.offered }

    /// What the C side calls back into. Not the connection itself: a callback that held the
    /// last reference to that would free the C object from its own thread.
    private final class Receiver: Sendable {
        let picture = RDPPicture(), events: RDPEvents, offered = Offered()
        /// Answers a certificate question that is still open when the user disconnects.
        let gate = Gate()
        init(_ events: RDPEvents) { self.events = events }

        static func from(_ context: UnsafeMutableRawPointer) -> Receiver { Unmanaged<Receiver>.fromOpaque(context).takeUnretainedValue() }

        /// Blocks the connection's thread until there is an answer.
        func ask(_ question: RDPCertificateQuestion) -> Bool {
            guard gate.open() else { return false }
            Task { [events, gate] in gate.answer(await events.certificate(question)) }
            return gate.wait()
        }
    }

    public init(_ options: RDPOptions, events: RDPEvents) throws(RDPProblem) {
        receiver = Receiver(events)
        var callbacks = fairlead_rdp_callbacks()
        // `receiver` outlives the C object: deinit waits until no callback can run any more.
        callbacks.decide = { context, host, port, der, length, flags in
            guard let context, let host, let der, length > 0 else { return Int32(FAIRLEAD_RDP_CERT_REFUSE) }
            let question = RDPCertificateQuestion(host: String(cString: host), port: port, der: Data(bytes: der, count: length), flags: flags)
            let accepted = Receiver.from(context).ask(question)
            return Int32(accepted ? FAIRLEAD_RDP_CERT_ACCEPT_ONCE : FAIRLEAD_RDP_CERT_REFUSE)
        }
        callbacks.state = { context, state, error, message in
            guard let context else { return }
            let events = Receiver.from(context).events
            switch state {
            case FAIRLEAD_RDP_STATE_AUTHENTICATING: events.signingIn()
            case FAIRLEAD_RDP_STATE_CONNECTED: events.connected()
            case FAIRLEAD_RDP_STATE_CLOSED: events.closed(RDPProblem(error, message.map { String(cString: $0) } ?? ""))
            default: break
            }
        }
        callbacks.frame = { context, frame in
            guard let context, let frame else { return }
            let me = Receiver.from(context)
            if me.picture.update(frame.pointee) { me.events.pictureChanged() }
        }
        callbacks.cursor = { context, cursor in
            guard let context, let c = cursor?.pointee else { return }
            let events = Receiver.from(context).events
            switch c.kind {
            case FAIRLEAD_RDP_CURSOR_HIDDEN: events.cursor(.hidden)
            case FAIRLEAD_RDP_CURSOR_IMAGE where c.pixels != nil:
                events.cursor(.image(pixels: Data(bytes: c.pixels, count: Int(c.width * c.height * 4)), width: Int(c.width), height: Int(c.height),
                                     hotspotX: Int(c.hotspot_x), hotspotY: Int(c.hotspot_y)))
            default: events.cursor(.standard)
            }
        }

        callbacks.clipboard = { context, text, units in
            guard let context, let text else { return }
            Receiver.from(context).events.clipboard(String(decoding: UnsafeBufferPointer(start: text, count: units), as: UTF16.self))
        }
        callbacks.files_offered = { context, number, accepted in
            guard let context else { return }
            let me = Receiver.from(context)
            if me.offered.isCurrent(number) { me.events.filesOffered(accepted) }
        }
        callbacks.read_file = { context, number, index, offset, buffer, size in
            guard let context, let buffer, let offer = Receiver.from(context).offered[number] else { return -1 }
            return Int64(offer.read(Int(index), at: offset, into: buffer, count: Int(size)))
        }

        var error = FAIRLEAD_RDP_OK
        let context = Unmanaged.passUnretained(receiver).toOpaque()
        var o = fairlead_rdp_options()
        // The C side copies every string before `create` returns.
        var strings: [UnsafeMutablePointer<CChar>] = []
        defer { strings.forEach { free($0) } }
        func c(_ text: String?) -> UnsafePointer<CChar>? {
            guard let text, !text.isEmpty, let copy = strdup(text) else { return nil }
            strings.append(copy)
            return UnsafePointer(copy)
        }
        o.host = c(options.host); o.port = options.port
        o.username = c(options.username); o.domain = c(options.domain)
        o.connect_path = c(options.socket)
        // A path that got lost on the way must not turn into a direct connection.
        if options.socket != nil, o.connect_path == nil { throw RDPProblem(FAIRLEAD_RDP_ERROR_INVALID_ARGUMENT, "") }
        o.width = options.width; o.height = options.height; o.scale_percent = options.scalePercent
        o.keyboard_layout = options.keyboardLayout
        o.connect_timeout_ms = options.timeoutSeconds * 1000
        o.allow_no_nla = options.allowWithoutNLA; o.allow_tls10 = options.allowTLS10
        o.require_tls13 = options.requiresTLS13; o.restricted_admin = options.restrictedAdmin
        o.play_audio = options.playsSound; o.play_audio_on_server = options.playsSoundOnServer; o.audio_quality = options.soundQuality
        o.share_microphone = options.sharesMicrophone; o.share_clipboard = options.sharesClipboard
        o.share_printers = options.sharesPrinters; o.share_smartcards = options.sharesSmartCards
        o.color_depth = options.colorDepth; o.network_type = options.networkType
        o.disable_wallpaper = !options.showsWallpaper; o.disable_themes = !options.showsThemes
        o.disable_font_smoothing = !options.smoothsFonts; o.disable_bitmap_cache = !options.cachesBitmaps
        o.enable_desktop_composition = options.composesDesktop; o.enable_full_window_drag = options.dragsWindows
        o.enable_menu_animations = options.animatesMenus
        o.admin_session = options.isAdminSession; o.load_balance_info = c(options.loadBalanceInfo)
        o.start_program = c(options.startProgram); o.start_folder = c(options.startFolder)
        rdp = fairlead_rdp_create(&o, &callbacks, context, &error)
        if rdp == nil { throw RDPProblem(error, "") }
    }

    deinit {
        gate.refuse()
        // Waits for the connection's thread, so nothing calls back into a dead object.
        fairlead_rdp_free(rdp)
    }

    public func connect(password: String) throws(RDPProblem) {
        var bytes = Array(password.utf8)
        defer { bytes.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        let error = bytes.withUnsafeBytes { raw in fairlead_rdp_connect(rdp, raw.bindMemory(to: CChar.self).baseAddress, raw.count) }
        if error != FAIRLEAD_RDP_OK { throw RDPProblem(error, "") }
    }

    /// Returns at once; `closed` follows.
    public func disconnect() {
        gate.refuse()
        fairlead_rdp_disconnect(rdp)
    }

    private final class Gate: @unchecked Sendable {
        private let condition = NSCondition()
        private var result: Bool?, refused = false

        func open() -> Bool { condition.withLock { result = nil; return !refused } }
        func answer(_ yes: Bool) { condition.withLock { if result == nil { result = yes }; condition.broadcast() } }
        func refuse() { condition.withLock { refused = true; condition.broadcast() } }
        func wait() -> Bool {
            condition.withLock {
                while result == nil, !refused { condition.wait() }
                return !refused && result == true
            }
        }
    }

    // MARK: Input

    public enum Button: Sendable { case left, right, middle, back, forward }

    public func move(_ x: UInt32, _ y: UInt32) { fairlead_rdp_mouse_move(rdp, x, y) }
    public func button(_ button: Button, down: Bool, _ x: UInt32, _ y: UInt32) {
        let code = switch button {
        case .left: FAIRLEAD_RDP_BUTTON_LEFT
        case .right: FAIRLEAD_RDP_BUTTON_RIGHT
        case .middle: FAIRLEAD_RDP_BUTTON_MIDDLE
        case .back: FAIRLEAD_RDP_BUTTON_BACK
        case .forward: FAIRLEAD_RDP_BUTTON_FORWARD
        }
        fairlead_rdp_mouse_button(rdp, code, down, x, y)
    }
    public func scroll(vertical: Int32, horizontal: Int32) { fairlead_rdp_scroll(rdp, vertical, horizontal) }
    public func key(_ scancode: UInt16, down: Bool, isRepeat: Bool = false) { if scancode != 0 { fairlead_rdp_key(rdp, scancode, down, isRepeat) } }
    public func type(_ text: String) {
        for unit in text.utf16 { fairlead_rdp_unicode(rdp, unit, true); fairlead_rdp_unicode(rdp, unit, false) }
    }
    public func focus(capsLock: Bool) { fairlead_rdp_focus(rdp, capsLock, true) }
    public func requestSize(width: UInt32, height: UInt32, scalePercent: UInt32) { fairlead_rdp_request_size(rdp, width, height, scalePercent) }
    /// Whether the server can change the size of its desktop. If not, scale the picture.
    public var canResize: Bool { fairlead_rdp_can_resize(rdp) }
    /// Offers the Mac's text to the server. Nothing else of the clipboard ever goes there.
    public func setClipboard(_ text: String) {
        let units = Array(text.utf16)
        _ = units.withUnsafeBufferPointer { fairlead_rdp_set_clipboard(rdp, $0.baseAddress, $0.count) }
    }
    /// Offers files to the server; `filesOffered` says whether it took them. Until they are
    /// withdrawn or something else is offered, the server can read exactly these.
    public func offer(_ files: FileOffer) -> Bool {
        withdrawFiles()
        var strings: [UnsafeMutablePointer<CChar>] = []
        defer { strings.forEach { free($0) } }
        var list: [fairlead_rdp_file] = []
        for entry in files.entries {
            guard let name = strdup(entry.name) else { return false }
            strings.append(name)
            var file = fairlead_rdp_file()
            file.name = UnsafePointer(name)
            file.folder = entry.isFolder; file.size = entry.size; file.modified = entry.modified
            list.append(file)
        }
        // Set first: the server may already ask before the call returns.
        offered.begin(files)
        let number = fairlead_rdp_offer_files(rdp, list, list.count)
        offered.number(number)
        return number != 0
    }

    public func withdrawFiles() {
        fairlead_rdp_withdraw_files(rdp)
        offered.end()
    }

    /// The files on offer, with the number that the C side gave them.
    private final class Offered: @unchecked Sendable {
        private let condition = NSCondition()
        private var files: FileOffer?, number: UInt32?

        func begin(_ new: FileOffer) { condition.withLock { files = new; number = nil } }
        func number(_ value: UInt32) { condition.withLock { number = value; if value == 0 { files = nil }; condition.broadcast() } }
        func end() {
            let old = condition.withLock { let old = files; files = nil; number = 0; condition.broadcast(); return old }
            old?.close()
        }
        subscript(_ wanted: UInt32) -> FileOffer? {
            condition.withLock {
                while files != nil, number == nil { condition.wait() } // until offer_files has returned
                return number == wanted ? files : nil
            }
        }
        func isCurrent(_ wanted: UInt32) -> Bool { self[wanted] != nil }
    }

    public static func scancode(forMacKey key: UInt16) -> UInt16 { fairlead_rdp_scancode_for_mac_key(key) }
}

extension RDPProblem: Error {
    init(_ error: fairlead_rdp_error, _ message: String) {
        kind = switch error {
        case FAIRLEAD_RDP_ERROR_CANCELLED: .cancelled
        case FAIRLEAD_RDP_ERROR_CERTIFICATE_REFUSED: .certificateRefused
        case FAIRLEAD_RDP_ERROR_LOGIN: .signIn
        case FAIRLEAD_RDP_ERROR_CONNECTION_LOST: .lost
        case FAIRLEAD_RDP_ERROR_ENDED_BY_SERVER, FAIRLEAD_RDP_ERROR_PICTURE_REFUSED, FAIRLEAD_RDP_OK: .endedByServer
        default: .other
        }
        self.message = message.isEmpty ? String(cString: fairlead_rdp_error_text(error)) : message
    }
}
