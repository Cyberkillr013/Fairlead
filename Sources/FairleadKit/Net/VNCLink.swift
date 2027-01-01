import Foundation

/// A connection to a VNC server or a Mac that reports on the main actor, in order.
@MainActor
public final class VNCLink {
    public enum Event: Sendable {
        /// Answer with `signIn`.
        case asked(needsUsername: Bool)
        case connected(name: String)
        /// Look with `takeChange`.
        case changed
        case cursor(VncCursor)
        case copied(String)
        case bell
        /// The last event.
        case closed(VncEnd)
    }

    private final class Reporter: VncEvents {
        @MainActor weak var link: VNCLink?
        init() {}

        /// The connection's thread waits, so a fast server can't get ahead of the screen.
        private func report(_ event: Event) { DispatchQueue.main.sync { MainActor.assumeIsolated { link?.onEvent(event) } } }
        func asked(needsUsername: Bool) { report(.asked(needsUsername: needsUsername)) }
        func connected(name: String) { report(.connected(name: name)) }
        func changed() { report(.changed) }
        func cursor(cursor: VncCursor) { report(.cursor(cursor)) }
        func copied(text: String) { report(.copied(text)) }
        func bell() { report(.bell) }
        func closed(end: VncEnd) { report(.closed(end)) }
    }

    private let connection: VncConnection, reporter = Reporter()
    private let onEvent: (Event) -> Void

    /// - Parameter isMac: accept only Apple's sign-in with a name and password.
    public init(to endpoint: Endpoint, isMac: Bool, viewOnly: Bool, onEvent: @escaping (Event) -> Void) {
        self.onEvent = onEvent
        connection = VncConnection.open(to: endpoint, appleOnly: isMac, viewOnly: viewOnly, events: reporter)
        reporter.link = self // before any report, since those need the main thread
    }

    public func signIn(username: String, password: String) { connection.signIn(username: username, password: password) }
    public func takeChange() -> VncChange? { connection.takeChange() }
    public func pointer(_ x: UInt32, _ y: UInt32, buttons: UInt8) { connection.pointer(x: x, y: y, buttons: buttons) }
    public func key(_ key: UInt32, down: Bool) { connection.key(key: key, down: down) }
    public func copy(_ text: String) { connection.copy(text: text) }

    /// No event comes after this.
    public func close() {
        reporter.link = nil
        connection.close()
    }
}

/// The numbers that X11, and so VNC, has for keys.
public enum Keysym {
    public static let shift: UInt32 = 0xFFE1, control: UInt32 = 0xFFE3, alt: UInt32 = 0xFFE9, delete: UInt32 = 0xFFFF
    /// What Macs take for Option. They take Alt for Command.
    public static let modeSwitch: UInt32 = 0xFF7E

    /// For keys that aren't characters, by the Mac's key code.
    private static let special: [UInt16: UInt32] = [
        0x24: 0xFF0D, 0x30: 0xFF09, 0x33: 0xFF08, 0x35: 0xFF1B, 0x75: 0xFFFF, 0x4C: 0xFF8D, 0x72: 0xFF63, 0x47: 0xFF7F, // Return, Tab, Backspace, Escape, Delete, Enter, Help, Clear
        0x73: 0xFF50, 0x7B: 0xFF51, 0x7E: 0xFF52, 0x7C: 0xFF53, 0x7D: 0xFF54, 0x74: 0xFF55, 0x79: 0xFF56, 0x77: 0xFF57, // Home, the arrows, Page Up and Down, End
        0x7A: 0xFFBE, 0x78: 0xFFBF, 0x63: 0xFFC0, 0x76: 0xFFC1, 0x60: 0xFFC2, 0x61: 0xFFC3, 0x62: 0xFFC4, 0x64: 0xFFC5, 0x65: 0xFFC6, 0x6D: 0xFFC7, // F1 to F10
        0x67: 0xFFC8, 0x6F: 0xFFC9, 0x69: 0xFFCA, 0x6B: 0xFFCB, 0x71: 0xFFCC, 0x6A: 0xFFCD, 0x40: 0xFFCE, 0x4F: 0xFFCF, 0x50: 0xFFD0, 0x5A: 0xFFD1, // F11 to F20
    ]

    /// - Parameter characters: what the key types.
    public static func forKey(_ code: UInt16, characters: String) -> UInt32? {
        special[code] ?? characters.unicodeScalars.first.flatMap(forCharacter)
    }

    public static func forCharacter(_ scalar: Unicode.Scalar) -> UInt32? {
        switch scalar.value {
        case 0x20...0x7E, 0xA0...0xFF: scalar.value
        case ..<0xA0, 0xF700...0xF8FF: nil // control characters, and Apple's own numbers for function keys
        default: 0x0100_0000 | scalar.value
        }
    }
}
