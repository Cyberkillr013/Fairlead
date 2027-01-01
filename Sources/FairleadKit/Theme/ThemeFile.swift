import Foundation

public struct ThemeError: LocalizedError, Equatable {
    public let message: String
    init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Themes as text files. They may come from anywhere, so only names and colours are
/// taken from them, and anything unexpected is refused rather than ignored.
extension Theme {
    static let maxFileSize = 64 * 1024
    public static let maxNameLength = 40

    /// A name that is fit to show, or `nil`.
    public static func cleanName(_ text: String) -> String? {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hidden: Set<Unicode.GeneralCategory> = [.control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned]
        guard !name.isEmpty, name.count <= maxNameLength, name.utf8.count <= maxNameLength * 8,
              !name.unicodeScalars.contains(where: { hidden.contains($0.properties.generalCategory) && $0 != "\u{200D}" }) else { return nil }
        return name
    }

    public init(file data: Data, id: String) throws {
        guard data.count <= Self.maxFileSize else { throw ThemeError("This file is too large for a theme.") }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ThemeError("This isn't a theme file.") }
        guard let format = root["format"] as? Int else { throw ThemeError("This isn't a theme file.") }
        guard format == 1 else { throw ThemeError("This theme was made for a newer version of Fairlead.") }
        try Self.check(root, allowed: ["format", "name", "light", "dark", "inlineTerminal"])
        guard let name = (root["name"] as? String).flatMap(Self.cleanName) else { throw ThemeError("The theme's name is missing or can't be used.") }
        let terminal = try root["inlineTerminal"].map { try TerminalPalette(file: $0) }
        self.init(id: id, name: name, light: try Self.side(root["light"], "light", hasOwn: terminal != nil),
                  dark: try Self.side(root["dark"], "dark", hasOwn: terminal != nil), terminal: terminal)
    }

    public var file: Data {
        func write(_ side: Side) -> [String: Any] { ["tint": side.tint.hex, "accent": side.accent.hex, "terminal": side.terminal] }
        var root: [String: Any] = ["format": 1, "name": name, "light": write(light), "dark": write(dark)]
        if let terminal {
            root["inlineTerminal"] = ["background": terminal.background.hex, "foreground": terminal.foreground.hex, "cursor": terminal.cursor.hex,
                                      "selection": terminal.selection.hex, "ansi": terminal.ansi.map(\.hex)] as [String: Any]
        }
        // Only strings, numbers and lists of them, so this can't fail.
        return (try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }

    private static func side(_ value: Any?, _ name: String, hasOwn: Bool) throws -> Side {
        guard let side = value as? [String: Any] else { throw ThemeError("The theme has no \(name) version.") }
        try check(side, allowed: ["tint", "accent", "terminal"])
        guard let terminal = side["terminal"] as? String, terminal == ownTerminal ? hasOwn : TerminalPalette.builtIn(terminal) != nil else {
            throw ThemeError("The theme's \(name) version uses terminal colors that Fairlead doesn't have.")
        }
        return Side(tint: try color(side, "tint"), accent: try color(side, "accent"), terminal: terminal)
    }

    fileprivate static func check(_ part: [String: Any], allowed: Set<String>) throws {
        if let extra = part.keys.filter({ !allowed.contains($0) }).min() { throw ThemeError("The theme has something Fairlead doesn't know: \(extra.prefix(40)).") }
    }

    fileprivate static func color(_ part: [String: Any], _ key: String) throws -> RGB {
        guard let color = (part[key] as? String).flatMap(RGB.init(hex:)) else { throw ThemeError("The color “\(key)” is missing or isn't written like #1a2b3c.") }
        return color
    }
}

extension TerminalPalette {
    fileprivate init(file value: Any) throws {
        guard let part = value as? [String: Any] else { throw ThemeError("The theme's terminal colors can't be read.") }
        try Theme.check(part, allowed: ["background", "foreground", "cursor", "selection", "ansi"])
        let ansi = (part["ansi"] as? [String] ?? []).compactMap(RGB.init(hex:))
        guard ansi.count == 16, (part["ansi"] as? [Any])?.count == 16 else { throw ThemeError("The theme needs exactly 16 terminal colors.") }
        self.init(id: Theme.ownTerminal, name: "From theme", background: try Theme.color(part, "background"), foreground: try Theme.color(part, "foreground"),
                  cursor: try Theme.color(part, "cursor"), selection: try Theme.color(part, "selection"), ansi: ansi)
    }
}

/// The user's own themes, one file each.
public struct ThemeStore: Sendable {
    public let folder: URL
    static let maxThemes = 200

    public init(folder: URL) { self.folder = folder }

    /// Every theme that can be read, by name, and the names of the files that can't.
    public func load() -> (themes: [Theme], unreadable: [String]) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        var themes: [Theme] = [], unreadable: [String] = []
        for file in files.filter({ $0.pathExtension == "json" }).sorted(by: { $0.path < $1.path }).prefix(Self.maxThemes) {
            let id = file.deletingPathExtension().lastPathComponent
            if Self.isID(id), let theme = try? Self.read(file, id: id) { themes.append(theme) } else { unreadable.append(file.lastPathComponent) }
        }
        return (themes.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }, unreadable)
    }

    /// Reads a theme from anywhere, as a new theme of the user's.
    public static func open(_ file: URL) throws -> Theme { try read(file, id: newID()) }

    public static func newID() -> String { "own-" + UUID().uuidString.lowercased() }

    public func save(_ theme: Theme) throws {
        guard Self.isID(theme.id), Theme.cleanName(theme.name) == theme.name else { throw ThemeError("A theme needs a name of up to \(Theme.maxNameLength) characters.") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try theme.file.write(to: url(theme.id), options: .atomic)
    }

    public func delete(_ id: String) throws {
        guard Self.isID(id) else { return }
        try FileManager.default.removeItem(at: url(id))
    }

    private func url(_ id: String) -> URL { folder.appending(path: "\(id).json") }

    /// Never the name of a built-in theme, and nothing that could lead out of the folder.
    private static func isID(_ id: String) -> Bool { id.wholeMatch(of: /own-[a-z0-9\-]{1,60}/) != nil }

    private static func read(_ file: URL, id: String) throws -> Theme {
        // A folder, a pipe or a huge file must not hold up the app.
        let about = try file.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard about.isRegularFile == true else { throw ThemeError("This isn't a theme file.") }
        guard about.fileSize ?? 0 <= Theme.maxFileSize else { throw ThemeError("This file is too large for a theme.") }
        return try Theme(file: Data(contentsOf: file), id: id)
    }
}
