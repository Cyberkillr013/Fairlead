import SwiftUI
import FairleadModel

@MainActor @Observable
final class AppModel {
    enum FocusRequest { case search, quickConnect }

    var catalog = Catalog(DemoData.items)
    var layout = SessionLayout()
    var selection: String?
    var query = ""
    var favoritesOnly = false
    var sidebarVisible = true
    var focusRequest: FocusRequest?
    private var quickCount = 0

    init() {
        ["dc01", "app03", "web01"].forEach { layout.open($0) }
        layout.toggleSplit()
        layout.focus(0)
        layout.open("dc01")
        selection = "dc01"
    }

    var visibleIDs: Set<String> { catalog.visibleIDs(query: query, favoritesOnly: favoritesOnly) }
    var isFiltering: Bool { favoritesOnly || !query.allSatisfy(\.isWhitespace) }
    var canConnectSelection: Bool { selection.flatMap { catalog[$0] }.map { $0.kind != .folder } ?? false }

    func connect(_ id: String) {
        guard let item = catalog[id], item.kind != .folder else { return }
        layout.open(id)
    }

    func quickConnect(_ text: String, kind: ItemKind) -> Bool {
        guard let target = QuickConnect(text) else { return false }
        quickCount += 1
        let id = "quick-\(quickCount)"
        catalog.add(Item(id: id, parent: DemoData.quickParent, kind: kind, name: target.host, host: target.host,
                         own: target.user.map { [.username: $0] } ?? [:]))
        layout.open(id)
        return true
    }

    func closeActive() { if let id = layout.activeTab { layout.close(id) } }
    func toggleSplit() { withAnimation(.snappy) { layout.toggleSplit() } }
    func toggleSidebar() { withAnimation(.snappy) { sidebarVisible.toggle() } }
}

/// Fake hosts from the documentation ranges (RFC 2606 and RFC 5737).
enum DemoData {
    /// Quick connections hang off an id that isn't in the tree, so the tree never lists them.
    static let quickParent = "quick-connect"

    static let items: [Item] = [
        Item(id: "prod", kind: .folder, name: "Production", own: [.username: "ops-admin", .domain: "CORP", .password: "In Keychain"]),
        Item(id: "win", parent: "prod", kind: .folder, name: "Windows servers"),
        Item(id: "dc01", parent: "win", kind: .rdp, name: "dc01", host: "dc01.corp.example", isFavorite: true),
        Item(id: "fs02", parent: "win", kind: .rdp, name: "fs02", host: "fs02.corp.example"),
        Item(id: "app03", parent: "win", kind: .rdp, name: "app03", host: "192.0.2.33", own: [.username: "app-deploy"]),
        Item(id: "lin", parent: "prod", kind: .folder, name: "Linux servers", own: [.username: "deploy"]),
        Item(id: "web01", parent: "lin", kind: .ssh, name: "web-01", host: "web-01.corp.example", isFavorite: true),
        Item(id: "web02", parent: "lin", kind: .ssh, name: "web-02", host: "web-02.corp.example"),
        Item(id: "db01", parent: "lin", kind: .ssh, name: "db-01", host: "192.0.2.61", own: [.username: "postgres"]),
        Item(id: "branch", kind: .folder, name: "Branch offices", own: [.username: "branch-support", .domain: "CORP", .password: "In Keychain"]),
        Item(id: "utr", parent: "branch", kind: .rdp, name: "utr-rds01", host: "utr-rds01.corp.example"),
        Item(id: "lab", kind: .folder, name: "Lab", own: [.username: "lab"]),
        Item(id: "old", parent: "lab", kind: .rdp, name: "legacy-hmi", host: "198.51.100.20", requiresNLA: false),
    ]
}
