import Foundation

/// A preference: its name in UserDefaults, its default, and what values make sense.
public struct SettingKey<Value: Sendable>: Sendable {
    public let name: String, standard: Value
    fileprivate let read: @Sendable (UserDefaults, String) -> Value?

    /// The value now. Anything unusable in the preferences counts as not set.
    @MainActor public var value: Value { value(in: .standard) }
    public func value(in store: UserDefaults) -> Value { read(store, name) ?? standard }
}

extension SettingKey where Value == Bool {
    init(_ name: String, _ standard: Bool) { self.init(name: name, standard: standard) { $0.object(forKey: $1) as? Bool } }
}

extension SettingKey where Value == String {
    init(_ name: String, _ standard: String) { self.init(name: name, standard: standard) { $0.string(forKey: $1) } }
}

extension SettingKey where Value == Int {
    init(_ name: String, _ standard: Int, in range: ClosedRange<Int>) {
        self.init(name: name, standard: standard) { store, name in
            (store.object(forKey: name) as? Int).map { min(max($0, range.lowerBound), range.upperBound) }
        }
    }
}

extension SettingKey where Value == Double {
    init(_ name: String, _ standard: Double, in range: ClosedRange<Double>) {
        self.init(name: name, standard: standard) { store, name in
            (store.object(forKey: name) as? Double).flatMap { $0.isFinite ? min(max($0, range.lowerBound), range.upperBound) : nil }
        }
    }
}

extension SettingKey where Value: RawRepresentable, Value.RawValue == String {
    init(_ name: String, _ standard: Value) {
        self.init(name: name, standard: standard) { $0.string(forKey: $1).flatMap(Value.init(rawValue:)) }
    }
}

public enum ConfirmClosing: String, CaseIterable, Sendable { case always, connected, never }
public enum QuickConnectKind: String, CaseIterable, Sendable {
    case rdp, ssh, sftp, vnc, ard, telnet, https, http
    public var kind: ItemKind {
        switch self {
        case .rdp: .rdp
        case .ssh: .ssh
        case .sftp: .sftp
        case .vnc: .vnc
        case .ard: .ard
        case .telnet: .telnet
        case .https: .https
        case .http: .http
        }
    }
}

/// The app's preferences. Never put a password here: see `DefaultSignIn`.
public enum Setting {
    // General
    public static let reopensSessions = SettingKey<Bool>("reopenSessions", false)
    public static let confirmCloseTab = SettingKey<ConfirmClosing>("confirmCloseTab", .connected)
    public static let confirmQuit = SettingKey<ConfirmClosing>("confirmQuit", .connected)
    public static let singleClickConnects = SettingKey<Bool>("singleClickConnects", false)
    public static let singleClickSwitches = SettingKey<Bool>("singleClickSwitches", false)
    public static let tracksActiveSession = SettingKey<Bool>("trackActiveSession", true)
    /// Asks GitHub for the newest version's number once a day. See `Updates`.
    public static let looksForUpdates = SettingKey<Bool>("lookForUpdates", true)
    // Tabs
    public static let opensTabsNextToCurrent = SettingKey<Bool>("tabsOpenNextToCurrent", false)
    public static let tabsShowProtocol = SettingKey<Bool>("tabsShowProtocol", false)
    public static let tabsShowUsername = SettingKey<Bool>("tabsShowUsername", false)
    public static let doubleClickClosesTab = SettingKey<Bool>("tabsDoubleClickCloses", false)
    public static let marksQuickConnectTabs = SettingKey<Bool>("tabsMarkQuickConnect", true)
    // Connections
    public static let quickConnectKind = SettingKey<QuickConnectKind>("quickConnectProtocol", .rdp)
    public static let defaultUsername = SettingKey<String>("defaultUsername", "")
    public static let defaultDomain = SettingKey<String>("defaultDomain", "")
    /// Only says that a default password is in the Keychain.
    public static let defaultPasswordSaved = SettingKey<Bool>("defaultPasswordSaved", false)
    /// Seconds to wait for a server to answer, for SSH and RDP.
    public static let connectionTimeout = SettingKey<Int>("connectionTimeout", 15, in: 5...120)
    /// For how many seconds a dropped session tries to come back by itself. 0 means never.
    public static let reconnectSeconds = SettingKey<Int>("reconnectSeconds", 60, in: 0...3600)
    // Terminal
    public static let terminalFontSize = SettingKey<Int>("terminalFontSize", 13, in: 9...32)
    public static let terminalScrollback = SettingKey<Int>("terminalScrollback", 10_000, in: 0...100_000)
    public static let terminalOptionIsMeta = SettingKey<Bool>("terminalOptionIsMeta", false)
    // How the app looks: see `StyleChoice`
    public static let appearance = SettingKey<Appearance>("appearance", .system)
    public static let windowTint = SettingKey<Double>("frostTint", 0.4, in: 0...0.9)
    public static let theme = SettingKey<String>("theme", Theme.fairlead.id)
    /// "#rrggbb", or nothing for the theme's.
    public static let accent = SettingKey<String>("accentColor", "")
    public static let appFont = SettingKey<AppFont>("appFont", .system)
    public static let appTextSize = SettingKey<AppTextSize>("appTextSize", .standard)
    public static let terminalPalette = SettingKey<String>("terminalPalette", "")
    public static let terminalFont = SettingKey<String>("terminalFont", "")
    // Activity log
    public static let writesLogFile = SettingKey<Bool>("activityLogFile", false)
    public static let showsLogOnError = SettingKey<Bool>("activityLogShowOnError", false)

    /// The saved connections that are open, for `reopensSessions`. Not a choice.
    public static let openSessions = "openSessions"
}

/// The username, domain and password for connections that have none themselves and
/// inherit none. The password is in the Keychain; the preferences only say it's there.
@MainActor
public struct DefaultSignIn {
    /// Has a dot, which an item's id can't, so no connection file can point at it.
    public static let vaultKey = "default.password"

    private let vault: any PasswordVault
    private let store: UserDefaults

    public init(vault: any PasswordVault, store: UserDefaults = .standard) { self.vault = vault; self.store = store }

    public var username: String { usable(.username, Setting.defaultUsername.value(in: store)) }
    public var domain: String { usable(.domain, Setting.defaultDomain.value(in: store)) }
    public var hasPassword: Bool { Setting.defaultPasswordSaved.value(in: store) }

    public func setPassword(_ password: String) throws {
        try vault.setPassword(password, for: Self.vaultKey)
        store.set(true, forKey: Setting.defaultPasswordSaved.name)
    }

    public func removePassword() throws {
        try vault.deletePassword(for: Self.vaultKey)
        store.set(false, forKey: Setting.defaultPasswordSaved.name)
    }

    /// Fills in what neither the item nor its folders decide. `decides` says whether they do.
    public func filling(_ settings: [Field: String], decides: (Field) -> Bool) -> [Field: String] {
        var settings = settings
        if !decides(.username), !username.isEmpty { settings[.username] = username }
        if !decides(.domain), !domain.isEmpty { settings[.domain] = domain }
        return settings
    }

    /// The default password belongs to the default username, so it is never sent
    /// along with another one. It is also never sent without encryption: the user chose
    /// it for all servers and may not think of the one where others can read it.
    ///
    /// - Parameter user: the username the session signs in with.
    public func password(user: String, kind: ItemKind, decides: (Field) -> Bool) throws -> String? {
        guard hasPassword, kind.isEncrypted, !user.isEmpty, user == username, !decides(.password), !decides(.username), kind != .rdp || !decides(.domain) else { return nil }
        return try vault.password(for: Self.vaultKey)
    }

    /// Preferences don't pass the core's checks, and a username ends up near ssh's arguments.
    private func usable(_ field: Field, _ text: String) -> String {
        Self.problem(field, text) == nil ? text : ""
    }

    /// Why this can't be the default username or domain, or `nil` if it can.
    public static func problem(_ field: Field, _ text: String) -> String? {
        if text.utf8.count > 256 { return "The \(field.title.lowercased()) is too long." }
        if text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) { return "The \(field.title.lowercased()) contains invalid characters." }
        if field == .username, text.hasPrefix("-") { return "A username can't start with a dash." }
        return nil
    }
}

/// The user's SSH options plus the app's timeout, unless they chose their own.
public func addingTimeout(_ seconds: Int, to options: [String]) -> [String] {
    options.contains { $0.lowercased().hasPrefix("connecttimeout=") } ? options : options + ["ConnectTimeout=\(seconds)"]
}
