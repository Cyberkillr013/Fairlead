import SwiftUI
import FairleadKit

/// Opens the connection file at launch, or explains why it can't.
@MainActor @Observable
final class Launch {
    private(set) var model: AppModel?
    private(set) var problem = ""
    private(set) var canSetAside = false

    private static var file: String {
        #if DEBUG
        if DebugSnapshot.isRequested { return DebugSnapshot.file }
        #endif
        return URL.applicationSupportDirectory.appending(path: "Fairlead/connections.json").path
    }

    private static var vault: any PasswordVault {
        #if DEBUG
        if DebugSnapshot.isRequested { return DebugSnapshot.NoVault() }
        #endif
        return KeychainVault()
    }

    init() { open() }

    func open() {
        do {
            model = AppModel(library: try Library(path: Self.file, vault: Self.vault))
        } catch {
            problem = userMessage(error)
            if case CoreError.Damaged = error { canSetAside = true } else { canSetAside = false }
        }
    }

    func setAsideAndStartEmpty() {
        do {
            let moved = try setAside(path: Self.file)
            open()
            model?.notice = Notice(title: "The damaged file was kept", text: "It is now named \(URL(filePath: moved).lastPathComponent), in the same folder.")
        } catch { problem = userMessage(error) }
    }
}

struct Notice: Identifiable {
    let id = UUID()
    var title: String, text: String
}

@MainActor @Observable
final class AppModel {
    enum FocusRequest { case search, quickConnect }

    let library: Library
    var layout = SessionLayout()
    var selection: String?
    var query = ""
    var favoritesOnly = false
    var sidebarVisible = true
    var focusRequest: FocusRequest?
    var editing: Item?
    var deleting: Item?
    var notice: Notice?
    private var quick: [String: Item] = [:]

    init(library: Library) {
        self.library = library
        selection = library.items.first?.id
    }

    var visibleIDs: Set<String> { library.visibleIDs(query: query, favoritesOnly: favoritesOnly) }
    var isFiltering: Bool { favoritesOnly || !query.allSatisfy(\.isWhitespace) }
    var selectedItem: Item? { selection.flatMap { library[$0] } }
    var canConnectSelection: Bool { selectedItem.map { !$0.isFolder } ?? false }

    /// A saved connection, or a one-off from Quick connect.
    func sessionItem(_ id: String) -> Item? { library[id] ?? quick[id] }

    func username(for id: String) -> String {
        quick[id]?.own[.username] ?? library.resolve(.username, for: id).value
    }

    /// Runs a change and shows a message if it is refused. Returns whether it worked.
    @discardableResult
    func attempt(_ title: String, _ change: () throws -> Void) -> Bool {
        do { try change(); return true } catch {
            notice = Notice(title: title, text: userMessage(error))
            return false
        }
    }

    func connect(_ id: String) {
        guard let item = library[id], !item.isFolder else { return }
        layout.open(id)
    }

    func quickConnect(_ text: String, kind: ItemKind) -> Bool {
        guard let target = parseQuickConnect(text: text) else { return false }
        let id = "quick-\(UUID())"
        var item = Item(new: kind, name: target.host, host: target.host, own: target.user.map { [.username: $0] } ?? [:])
        item.id = id
        quick[id] = item
        layout.open(id)
        return true
    }

    func add(_ kind: ItemKind) {
        let folder = selectedItem.flatMap { $0.isFolder ? $0.id : $0.parent }
        editing = Item(new: kind, parent: folder)
    }

    func duplicate(_ id: String) {
        attempt("Couldn't duplicate") { selection = try library.duplicate(id) }
    }

    func toggleFavorite(_ id: String) {
        attempt("Couldn't change the favorite") { try library.toggleFavorite(id) }
    }

    func confirmDelete() {
        guard let item = deleting else { return }
        deleting = nil
        attempt("Some of this couldn't be deleted") { try library.delete(item.id) }
        for id in layout.openTabs where sessionItem(id) == nil { layout.close(id) }
        if selectedItem == nil { selection = library.items.first { $0.id == item.parent }?.id }
    }

    func count(inside item: Item) -> Int { library.items.count { $0.id != item.id && library.isInside($0.id, item.id) } }

    func closeActive() { if let id = layout.activeTab { layout.close(id) } }
    func toggleSplit() { withAnimation(.snappy) { layout.toggleSplit() } }
    func toggleSidebar() { withAnimation(.snappy) { sidebarVisible.toggle() } }

    /// Fake hosts from the ranges reserved for documentation (RFC 2606 and RFC 5737).
    func addExamples() {
        attempt("Couldn't add the examples") {
            let prod = try library.save(Item(new: .folder, name: "Production", own: [.username: "ops-admin", .domain: "CORP"]))
            let win = try library.save(Item(new: .folder, name: "Windows servers", parent: prod))
            let first = try library.save(Item(new: .rdp, name: "dc01", host: "dc01.corp.example", parent: win, favorite: true))
            try library.save(Item(new: .rdp, name: "fs02", host: "fs02.corp.example", parent: win))
            try library.save(Item(new: .rdp, name: "app03", host: "192.0.2.33", parent: win, own: [.username: "app-deploy"]))
            let lin = try library.save(Item(new: .folder, name: "Linux servers", parent: prod, own: [.username: "deploy"]))
            try library.save(Item(new: .ssh, name: "web-01", host: "web-01.corp.example", parent: lin, favorite: true))
            try library.save(Item(new: .ssh, name: "db-01", host: "192.0.2.61", parent: lin, own: [.username: "postgres"]))
            let lab = try library.save(Item(new: .folder, name: "Lab", own: [.username: "lab"]))
            try library.save(Item(new: .rdp, name: "legacy-hmi", host: "198.51.100.20", parent: lab, nlaRequired: false))
            selection = first
        }
    }
}
