import Foundation
import Observation

/// What to do with an item's own password when saving it.
/// Not printable on purpose, so a password can't end up in a log.
public enum PasswordChange: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    case unchanged, set(String), ask, inherit

    public var description: String {
        switch self {
        case .unchanged: "unchanged"
        case .set: "set (hidden)"
        case .ask: "ask"
        case .inherit: "inherit"
        }
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// The saved connections together with their Keychain entries.
///
/// Rule: an item says its password is saved only once the Keychain has it.
@MainActor @Observable
public final class Library {
    public private(set) var items: [Item]
    private let store: Store
    private let vault: any PasswordVault

    public init(path: String, vault: any PasswordVault) throws {
        store = try Store.open(path: path)
        self.vault = vault
        items = store.items()
    }

    public subscript(id: String) -> Item? { items.first { $0.id == id } }

    public func resolve(_ field: Field, for id: String) -> Resolved { store.resolve(id: id, field: field) }

    public func visibleIDs(query: String, favoritesOnly: Bool) -> Set<String> {
        _ = items // so views refresh when the tree changes
        return Set(store.visibleIds(query: query, favoritesOnly: favoritesOnly))
    }

    public func isInside(_ id: String, _ ancestor: String) -> Bool {
        var next: String? = id
        while let current = next {
            if current == ancestor { return true }
            next = self[current]?.parent
        }
        return false
    }

    /// Adds (empty id) or updates an item and returns its id.
    @discardableResult
    public func save(_ item: Item, password: PasswordChange = .unchanged) throws -> String {
        defer { items = store.items() }
        var item = item
        let isNew = item.id.isEmpty
        // The password state only ever changes below, never through `item.own`.
        item.own[.password] = isNew ? nil : self[item.id]?.own[.password]
        if isNew { item.id = try store.add(item: item) } else { try store.update(item: item) }

        switch password {
        case .unchanged: break
        case .set(let secret):
            do { try vault.setPassword(secret, for: item.id) } catch {
                if isNew { _ = try? store.delete(id: item.id) }
                throw error
            }
            item.own[.password] = PasswordMode.saved
            try store.update(item: item)
        case .ask, .inherit:
            if case .ask = password { item.own[.password] = PasswordMode.ask } else { item.own[.password] = nil }
            try store.update(item: item)
            try vault.deletePassword(for: item.id)
        }
        return item.id
    }

    public func set(_ field: Field, to value: String?, for id: String) throws {
        guard field != .password, var item = self[id] else { return }
        item.own[field] = value
        try save(item)
    }

    /// Deletes an item, everything in it and all their passwords. Returns the deleted ids.
    @discardableResult
    public func delete(_ id: String) throws -> [String] {
        let gone = try store.delete(id: id)
        items = store.items()
        var failure: (any Error)?
        for id in gone {
            do { try vault.deletePassword(for: id) } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
        return gone
    }

    public func duplicate(_ id: String) throws -> String {
        let copy = try store.duplicate(id: id)
        items = store.items()
        // If the Keychain says no, the copy simply keeps asking for its password.
        if self[id]?.own[.password] == PasswordMode.saved,
           let secret = try? vault.password(for: id), let item = self[copy] {
            _ = try? save(item, password: .set(secret))
        }
        return copy
    }

    public func move(_ id: String, into parent: String?, before sibling: String?) throws {
        try store.moveItem(id: id, parent: parent, before: sibling)
        items = store.items()
    }

    public func toggleFavorite(_ id: String) throws {
        guard var item = self[id], !item.isFolder else { return }
        item.favorite.toggle()
        try save(item)
    }
}
