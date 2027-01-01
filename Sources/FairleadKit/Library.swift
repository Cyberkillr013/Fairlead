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

    /// The tab color of every item that has one, its own or the one it inherits. All at
    /// once, because the tree asks for every item each time it changes.
    public func tabColors() -> [String: RGB] {
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        var found: [String: RGB?] = [:]
        func color(_ item: Item) -> RGB? {
            if let known = found[item.id] { return known }
            let value = item.own[.tabColor].map { RGB(hex: $0) } ?? item.parent.flatMap { byID[$0] }.flatMap(color)
            found[item.id] = .some(value)
            return value
        }
        return items.reduce(into: [:]) { $0[$1.id] = color($1) }
    }

    public func visibleIDs(query: String, favoritesOnly: Bool) -> Set<String> {
        _ = items // so views refresh when the tree changes
        return Set(store.visibleIds(query: query, favoritesOnly: favoritesOnly))
    }

    /// Every setting to open a connection with. Imported settings that wait for a
    /// review are off here, so use this and not `resolve` to act on a setting.
    public func effective(for id: String) throws -> [Field: String] { try store.effective(id: id) }

    /// Settings from an import or a backup that stay off until the user has seen them,
    /// with everything else a review of them would turn on. Show the whole list.
    public func pendingReview(for id: String) -> [PendingSetting] {
        _ = items // so views refresh when the tree changes
        return store.pendingReview(id: id)
    }

    /// Turns on exactly the list that `pendingReview(for:)` gave and the user has
    /// seen. Throws if anything in it has changed since.
    public func markReviewed(_ id: String, shown: [PendingSetting]) throws {
        try store.markReviewed(id: id, shown: shown)
        items = store.items()
    }

    /// The saved password an item signs in with, or the one for its gateway: its
    /// own or the one it inherits.
    public func savedPassword(_ field: Field = .password, for id: String) throws -> String? {
        let resolved = resolve(field, for: id)
        guard resolved.value == PasswordMode.saved, let source = resolved.sourceId,
              let key = passwordKey(id: source, field: field) else { return nil }
        return try vault.password(for: key)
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
    public func save(_ item: Item, password: PasswordChange = .unchanged,
                     gatewayPassword: PasswordChange = .unchanged) throws -> String {
        defer { items = store.items() }
        var item = item
        let isNew = item.id.isEmpty
        // The password states only ever change below, never through `item.own`.
        for field in Field.passwords { item.own[field] = isNew ? nil : self[item.id]?.own[field] }
        if isNew { item.id = try store.add(item: item) } else { try store.update(item: item) }

        do {
            try apply(password, to: .password, of: &item)
            try apply(gatewayPassword, to: .gatewayPassword, of: &item)
        } catch {
            if isNew {
                _ = try? store.delete(id: item.id)
                try? removeUnusedPasswords()
            }
            throw error
        }
        return item.id
    }

    private func apply(_ change: PasswordChange, to field: Field, of item: inout Item) throws {
        guard let key = passwordKey(id: item.id, field: field) else { return }
        switch change {
        case .unchanged: break
        case .set(let secret):
            try vault.setPassword(secret, for: key)
            item.own[field] = PasswordMode.saved
            try store.update(item: item)
        case .ask, .inherit:
            if case .ask = change { item.own[field] = PasswordMode.ask } else { item.own[field] = nil }
            try store.update(item: item)
            try vault.deletePassword(for: key)
        }
    }

    public func set(_ field: Field, to value: String?, for id: String) throws {
        guard !Field.passwords.contains(field), var item = self[id] else { return }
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
        guard let keys = try? store.purgeablePasswords(), !keys.isEmpty else { return }
        for key in keys { try vault.deletePassword(for: key) }
        try store.passwordsPurged(keys: keys)
    }

    /// Imports everything in the plan. Returns how many passwords the Keychain
    /// refused; those connections simply ask for theirs.
    public func importPlan(_ plan: ImportPlan) throws -> Int {
        try store.import(plan: plan)
        defer { items = store.items() }
        var saved: [String] = [], refused = 0
        for key in plan.passwordIds() {
            guard let secret = plan.password(key: key) else { continue }
            do { try vault.setPassword(secret, for: key); saved.append(key) } catch { refused += 1 }
        }
        try store.passwordsSaved(keys: saved)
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
        for var item in items {
            let gone = Field.passwords.filter { field in
                item.own[field] == PasswordMode.saved && passwordKey(id: item.id, field: field).map(stored.contains) != true
            }
            guard !gone.isEmpty else { continue }
            for field in gone { item.own[field] = PasswordMode.ask }
            try store.update(item: item)
        }
        items = store.items()
    }

    public func duplicate(_ id: String) throws -> String {
        let copy = try store.duplicate(id: id)
        items = store.items()
        // If the Keychain says no, the copy simply keeps asking for its passwords.
        func change(_ field: Field) -> PasswordChange {
            guard self[id]?.own[field] == PasswordMode.saved, let key = passwordKey(id: id, field: field),
                  let secret = try? vault.password(for: key) else { return .unchanged }
            return .set(secret)
        }
        if let item = self[copy] { _ = try? save(item, password: change(.password), gatewayPassword: change(.gatewayPassword)) }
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
