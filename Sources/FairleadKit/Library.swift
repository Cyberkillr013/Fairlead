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

    /// The saved password an item signs in with: its own or the one it inherits.
    public func savedPassword(for id: String) throws -> String? {
        let resolved = resolve(.password, for: id)
        guard resolved.value == PasswordMode.saved, let source = resolved.sourceId else { return nil }
        return try vault.password(for: source)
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

    /// Deletes an item and everything in it. Their passwords leave the Keychain
    /// once no backup could bring the items back. Returns the deleted ids.
    @discardableResult
    public func delete(_ id: String) throws -> [String] {
        let gone = try store.delete(id: id)
        items = store.items()
        try removeUnusedPasswords()
        return gone
    }

    /// Removes the Keychain entries that neither the tree nor any backup needs.
    public func removeUnusedPasswords() throws {
        // An unreadable backup might still need one, so then nothing is removed.
        guard let ids = try? store.purgeablePasswords(), !ids.isEmpty else { return }
        for id in ids { try vault.deletePassword(for: id) }
        try store.passwordsPurged(ids: ids)
    }

    /// Imports everything in the plan. Returns how many passwords the Keychain
    /// refused; those connections simply ask for theirs.
    public func importPlan(_ plan: ImportPlan) throws -> Int {
        try store.import(plan: plan)
        defer { items = store.items() }
        var saved: [String] = [], refused = 0
        for id in plan.passwordIds() {
            guard let secret = plan.password(id: id) else { continue }
            do { try vault.setPassword(secret, for: id); saved.append(id) } catch { refused += 1 }
        }
        try store.passwordsSaved(ids: saved)
        return refused
    }

    // MARK: Backups

    public func setBackupPolicy(_ policy: BackupPolicy) throws { try store.setBackupPolicy(policy: policy) }
    public var backupFolder: String { store.backupFolder() }
    public func backups() throws -> [BackupInfo] { try store.backups() }
    public func backUpNow() throws { try store.backUpNow() }
    public func previewRestore(_ name: String) throws -> RestorePreview { try store.previewRestore(name: name) }

    /// Why the last automatic backup failed, once.
    public func takeBackupProblem() -> String? { store.takeBackupProblem() }

    /// Runs off the main thread, since a backup folder may be on a slow disk.
    public func backUpIfDue(every seconds: UInt64) async throws {
        let store = store
        _ = try await Task.detached { try store.backUpIfDue(minAgeSeconds: seconds) }.value
        try removeUnusedPasswords()
    }

    public func deleteBackup(_ name: String) throws {
        try store.deleteBackup(name: name)
        try removeUnusedPasswords()
    }

    public func restore(_ name: String) throws {
        try store.restore(name: name)
        items = store.items()
        // The backup may say a password is saved that was removed since. Ask instead.
        guard let stored = try? vault.storedIDs() else { return }
        for var item in items where item.own[.password] == PasswordMode.saved && !stored.contains(item.id) {
            item.own[.password] = PasswordMode.ask
            try store.update(item: item)
        }
        items = store.items()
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
