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
    /// Others on the network can read and change everything, unless it goes through SSH.
    public var isUnencrypted: Bool { !isFolder && !kind.isEncrypted }
}

extension ItemKind {
    public var defaultPort: UInt16 { kindInfo(kind: self).defaultPort }
    public var title: String { kindInfo(kind: self).title }
    public var isWeb: Bool { self == .https || self == .http }
    /// Whether the server proves who it is with a certificate, as opposed to a host key or nothing.
    public var usesCertificate: Bool { self == .rdp || self == .https }
    public var isEncrypted: Bool { kindInfo(kind: self).encrypted }

    /// The SF Symbol for connections without an icon of their own.
    public var symbol: String {
        switch self {
        case .folder: "folder"
        case .rdp: "display"
        case .ssh: "terminal"
        case .sftp: "externaldrive.connected.to.line.below"
        case .vnc: "rectangle.on.rectangle"
        case .ard: "macwindow"
        case .telnet: "cable.connector"
        case .https: "globe"
        case .http: "globe.badge.chevron.backward"
        }
    }
}

extension Field {
    /// Fields that only say whether a password is saved. The password is in the Keychain.
    public static let passwords: [Field] = [.password, .gatewayPassword]

    /// The value of `.tunnel` when the connection it pointed at was deleted.
    public static let missingTunnel = "!missing"

    public var title: String { fieldInfo(field: self).title }

    /// The values to choose from, or `nil` for free text.
    public var choices: [String]? {
        let values = fieldInfo(field: self).choices.map(\.value)
        return values.isEmpty ? nil : values
    }

    public func display(_ value: String) -> String {
        if let choice = fieldInfo(field: self).choices.first(where: { $0.value == value }) { return choice.title }
        return switch self {
        case .resolution: value.replacing("x", with: " × ")
        case .tunnel where value == Field.missingTunnel: "Deleted connection"
        case .sshOptions: value.replacing("\n", with: ", ")
        default: value
        }
    }
}

extension Icon: CaseIterable {
    public static let allCases: [Icon] = [
        .server, .database, .web, .mail, .files, .directory, .firewall, .router, .switch, .wifi, .cloud, .virtualMachine,
        .workstation, .terminal, .build, .backup, .log, .printer, .phone, .finance, .security, .production, .staging, .test,
    ]

    public var title: String {
        switch self {
        case .server: "Server"
        case .database: "Database"
        case .web: "Web server"
        case .mail: "Mail server"
        case .files: "File server"
        case .directory: "Directory"
        case .firewall: "Firewall"
        case .router: "Router"
        case .switch: "Switch"
        case .wifi: "Wi-Fi"
        case .cloud: "Cloud"
        case .virtualMachine: "Virtual machine"
        case .workstation: "Workstation"
        case .terminal: "Terminal"
        case .build: "Build server"
        case .backup: "Backup"
        case .log: "Logs"
        case .printer: "Printer"
        case .phone: "Phone"
        case .finance: "Finance"
        case .security: "Security"
        case .production: "Production"
        case .staging: "Staging"
        case .test: "Test"
        }
    }

    /// The SF Symbol to draw.
    public var symbol: String {
        switch self {
        case .server: "server.rack"
        case .database: "cylinder.split.1x2"
        case .web: "globe"
        case .mail: "envelope"
        case .files: "externaldrive"
        case .directory: "person.2"
        case .firewall: "flame"
        case .router: "wifi.router"
        case .switch: "network"
        case .wifi: "wifi"
        case .cloud: "cloud"
        case .virtualMachine: "square.stack.3d.up"
        case .workstation: "desktopcomputer"
        case .terminal: "terminal"
        case .build: "hammer"
        case .backup: "clock.arrow.circlepath"
        case .log: "doc.text"
        case .printer: "printer"
        case .phone: "phone"
        case .finance: "banknote"
        case .security: "lock.shield"
        case .production: "bolt"
        case .staging: "theatermasks"
        case .test: "testtube.2"
        }
    }
}

public enum PasswordMode {
    public static let saved = "saved"
    public static let ask = "ask"
}

/// Text to show for any error, without leaking internals.
extension Item {
    /// The user may fill in a name, an address, or both. A name alone is also the address,
    /// and an address alone is also the name.
    public func completed() -> Item {
        var item = self
        item.name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !item.isFolder else { return item }
        item.host = item.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if item.kind.isWeb, let address = parseWebAddress(text: item.host) {
            // Someone may paste the whole address.
            if let kind = address.kind, kind != item.kind {
                if item.port == item.kind.defaultPort { item.port = kind.defaultPort }
                item.kind = kind
            }
            item.host = address.host
            if let port = address.port { item.port = port }
            if !address.path.isEmpty { item.own[.webPath] = address.path }
        }
        if item.host.isEmpty { item.host = item.name }
        if item.name.isEmpty { item.name = item.host }
        return item
    }
}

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
    case ImportError.Cancelled: "The import was cancelled."
    case let error as KeychainError: error.message
    default: error.localizedDescription
    }
}
