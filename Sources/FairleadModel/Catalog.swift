/// The connection tree as the UI sees it.
///
/// Milestone 1 keeps this in Swift with fake data. The Rust core takes over
/// storage and inheritance in milestone 2.
public enum ItemKind: String, Sendable { case folder, rdp, ssh }

public enum Field: String, CaseIterable, Sendable {
    case username, domain, password, clipboard, resolution

    public var title: String {
        switch self {
        case .username: "Username"
        case .domain: "Domain"
        case .password: "Password"
        case .clipboard: "Clipboard"
        case .resolution: "Resolution"
        }
    }

    var appDefault: String {
        switch self {
        case .username, .domain: ""
        case .password: "Ask every time"
        case .clipboard: "On"
        case .resolution: "Fit to window"
        }
    }

    public static func applying(to kind: ItemKind) -> [Field] {
        kind == .ssh ? [.username, .password] : allCases
    }
}

public struct Item: Identifiable, Equatable, Sendable {
    public let id: String
    public var parent: String?
    public var kind: ItemKind
    public var name: String
    public var host: String
    public var port: Int
    /// Values set on this item. A missing field is inherited.
    public var own: [Field: String]
    public var isFavorite: Bool
    /// NLA is required unless this one connection opts out. Never inherited.
    public var requiresNLA: Bool

    public init(id: String, parent: String? = nil, kind: ItemKind, name: String, host: String = "",
                port: Int? = nil, own: [Field: String] = [:], isFavorite: Bool = false, requiresNLA: Bool = true) {
        self.id = id; self.parent = parent; self.kind = kind; self.name = name; self.host = host
        self.port = port ?? (kind == .ssh ? 22 : 3389)
        self.own = own; self.isFavorite = isFavorite; self.requiresNLA = requiresNLA
    }

    public var hasSecurityException: Bool { kind == .rdp && !requiresNLA }
}

public struct Resolved: Equatable, Sendable {
    public enum Source: Equatable, Sendable { case own, folder(String), appDefault }
    public let value: String
    public let source: Source
}

public struct Catalog: Equatable, Sendable {
    public private(set) var items: [Item]

    public init(_ items: [Item]) { self.items = items }

    public subscript(id: String) -> Item? { items.first { $0.id == id } }

    public func children(of parent: String?) -> [Item] { items.filter { $0.parent == parent } }

    public mutating func toggleFavorite(_ id: String) {
        guard let i = items.firstIndex(where: { $0.id == id && $0.kind != .folder }) else { return }
        items[i].isFavorite.toggle()
    }

    public mutating func add(_ item: Item) {
        guard self[item.id] == nil else { return }
        items.append(item)
    }

    public func resolve(_ field: Field, for id: String) -> Resolved {
        guard let item = self[id] else { return Resolved(value: field.appDefault, source: .appDefault) }
        if let value = item.own[field] { return Resolved(value: value, source: .own) }
        var seen: Set<String> = [id]
        var next = item.parent
        // `seen` stops a damaged tree with a loop from hanging the app.
        while let parentID = next, seen.insert(parentID).inserted, let folder = self[parentID] {
            if let value = folder.own[field] { return Resolved(value: value, source: .folder(folder.name)) }
            next = folder.parent
        }
        return Resolved(value: field.appDefault, source: .appDefault)
    }

    /// Items to show for a search: matching connections plus the folders that lead to them.
    public func visibleIDs(query: String, favoritesOnly: Bool) -> Set<String> {
        let needle = query.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        if needle.isEmpty && !favoritesOnly { return Set(items.map(\.id)) }
        var visible: Set<String> = []
        for item in items where item.kind != .folder {
            guard !favoritesOnly || item.isFavorite,
                  needle.isEmpty || item.name.lowercased().contains(needle) || item.host.lowercased().contains(needle)
            else { continue }
            var next: String? = item.id
            while let id = next, visible.insert(id).inserted { next = self[id]?.parent }
        }
        return visible
    }
}
