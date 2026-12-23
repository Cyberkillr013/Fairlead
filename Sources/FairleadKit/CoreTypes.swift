@_exported import FairleadCore

extension Item: Identifiable {}

extension Item {
    /// A new, unsaved item. The core gives it an id when it is added.
    public init(new kind: ItemKind, name: String = "", host: String = "", parent: String? = nil,
                own: [Field: String] = [:], favorite: Bool = false, nlaRequired: Bool = true) {
        self.init(id: "", parent: parent, kind: kind, name: name, host: host, port: kind.defaultPort, own: own,
                  favorite: favorite, nlaRequired: nlaRequired, minTls: .tls12)
    }

    public var isFolder: Bool { kind == .folder }
    public var hasSecurityException: Bool { kind == .rdp && (!nlaRequired || minTls == .tls10) }
}

extension ItemKind {
    public var defaultPort: UInt16 { self == .ssh ? 22 : 3389 }
}

extension Field {
    public var title: String {
        switch self {
        case .username: "Username"
        case .domain: "Domain"
        case .password: "Password"
        case .clipboard: "Clipboard"
        case .resolution: "Resolution"
        }
    }

    /// The values to choose from, or `nil` for free text.
    public var choices: [String]? {
        switch self {
        case .username, .domain: nil
        case .password: [PasswordMode.saved, PasswordMode.ask]
        case .clipboard: ["on", "off"]
        case .resolution: ["fit", "1280x800", "1600x900", "1920x1080", "2560x1440"]
        }
    }

    public func display(_ value: String) -> String {
        switch (self, value) {
        case (.password, PasswordMode.saved): "In Keychain"
        case (.password, _): "Ask every time"
        case (.clipboard, "on"): "On"
        case (.clipboard, _): "Off"
        case (.resolution, "fit"): "Fit to window"
        case (.resolution, _): value.replacing("x", with: " × ")
        default: value
        }
    }
}

public enum PasswordMode {
    public static let saved = "saved"
    public static let ask = "ask"
}

/// Text to show for any error, without leaking internals.
public func userMessage(_ error: any Error) -> String {
    switch error {
    case CoreError.Invalid(let message): message
    case CoreError.NotFound: "That item no longer exists."
    case CoreError.Damaged(let message): "The connection file can't be read: \(message)."
    case CoreError.TooNew: "The connection file was made by a newer version of Fairlead."
    case CoreError.Io(let message): "The connection file couldn't be opened or saved: \(message)."
    case ImportError.WrongPassword: "That master password doesn't unlock this file."
    case ImportError.NotMRemoteNg: "This isn't an mRemoteNG connection file."
    case ImportError.Unsupported(let message): message
    case ImportError.Damaged(let message): "The file is damaged: \(message)."
    case ImportError.Io(let message): "The file couldn't be opened: \(message)."
    case let error as KeychainError: error.message
    default: error.localizedDescription
    }
}
