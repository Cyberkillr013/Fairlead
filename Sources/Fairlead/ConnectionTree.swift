import SwiftUI
import AppKit
import FairleadModel

/// The connection tree. AppKit's outline view gives native keyboard control,
/// type-select, double-click and context menus.
struct ConnectionTree: NSViewRepresentable {
    @Environment(AppModel.self) private var model

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        let tree = TreeView()
        let column = NSTableColumn(identifier: .init("name"))
        tree.addTableColumn(column)
        tree.outlineTableColumn = column
        tree.headerView = nil
        tree.style = .inset // .sourceList brings its own backdrop and dims text
        tree.backgroundColor = .clear
        tree.rowHeight = 26
        tree.indentationPerLevel = 14
        tree.setAccessibilityLabel("Connections")
        tree.dataSource = context.coordinator
        tree.delegate = context.coordinator
        tree.target = context.coordinator
        tree.doubleAction = #selector(Coordinator.activateClicked)
        tree.onReturn = { [weak c = context.coordinator] in c?.activate(row: tree.selectedRow) }
        let menu = NSMenu()
        menu.delegate = context.coordinator
        tree.menu = menu
        context.coordinator.tree = tree

        let scroll = NSScrollView()
        scroll.documentView = tree
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.update(.init(catalog: model.catalog, visible: model.visibleIDs,
                                         open: Set(model.layout.openTabs), filtering: model.isFiltering),
                                   selection: model.selection)
    }

    final class TreeView: NSOutlineView {
        var onReturn: () -> Void = {}
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 36 || event.keyCode == 76 { onReturn() } else { super.keyDown(with: event) }
        }
        override var mouseDownCanMoveWindow: Bool { false }
    }

    /// Outline views compare items by identity, so each id keeps one object.
    final class Ref: NSObject {
        let id: String
        init(_ id: String) { self.id = id }
    }

    struct Snapshot: Equatable {
        var catalog: Catalog, visible: Set<String>, open: Set<String>, filtering: Bool
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
        let model: AppModel
        weak var tree: TreeView?
        private var snapshot: Snapshot?
        private var refs: [String: Ref] = [:]
        private var collapsed: Set<String> = []
        private var isUpdating = false

        init(model: AppModel) { self.model = model }

        func update(_ new: Snapshot, selection: String?) {
            guard let tree else { return }
            isUpdating = true
            defer { isUpdating = false }
            if new != snapshot {
                snapshot = new
                tree.reloadData()
                expand(nil)
            }
            let row = selection.flatMap { refs[$0] }.map { tree.row(forItem: $0) } ?? -1
            if row != tree.selectedRow {
                if row >= 0 { tree.selectRowIndexes([row], byExtendingSelection: false) } else { tree.deselectAll(nil) }
            }
        }

        private func expand(_ parent: String?) {
            guard let snapshot, let tree else { return }
            for child in children(parent) where child.kind == .folder && (snapshot.filtering || !collapsed.contains(child.id)) {
                tree.expandItem(ref(child.id))
                expand(child.id)
            }
        }

        private func children(_ parent: String?) -> [Item] {
            guard let snapshot else { return [] }
            return snapshot.catalog.children(of: parent).filter { snapshot.visible.contains($0.id) }
        }

        private func ref(_ id: String) -> Ref {
            if let ref = refs[id] { return ref }
            let ref = Ref(id)
            refs[id] = ref
            return ref
        }

        private func item(_ any: Any?) -> Item? { (any as? Ref).flatMap { snapshot?.catalog[$0.id] } }

        func activate(row: Int) {
            guard let tree, row >= 0, let ref = tree.item(atRow: row), let item = item(ref) else { return }
            if item.kind != .folder { model.connect(item.id) }
            else if tree.isItemExpanded(ref) { tree.animator().collapseItem(ref) }
            else { tree.animator().expandItem(ref) }
        }

        @objc func activateClicked() { activate(row: tree?.clickedRow ?? -1) }

        // MARK: Data source

        func outlineView(_ view: NSOutlineView, numberOfChildrenOfItem any: Any?) -> Int { children((any as? Ref)?.id).count }
        func outlineView(_ view: NSOutlineView, child index: Int, ofItem any: Any?) -> Any { ref(children((any as? Ref)?.id)[index].id) }
        func outlineView(_ view: NSOutlineView, isItemExpandable any: Any) -> Bool { item(any)?.kind == .folder }
        func outlineView(_ view: NSOutlineView, typeSelectStringFor column: NSTableColumn?, item any: Any) -> String? { item(any)?.name }

        // MARK: Delegate

        func outlineView(_ view: NSOutlineView, viewFor column: NSTableColumn?, item any: Any) -> NSView? {
            guard let item = item(any), let snapshot else { return nil }
            let id = NSUserInterfaceItemIdentifier("row")
            let cell = view.makeView(withIdentifier: id, owner: nil) as? RowView ?? RowView(identifier: id)
            cell.show(item, connected: snapshot.open.contains(item.id))
            return cell
        }

        func outlineView(_ view: NSOutlineView, rowViewForItem any: Any) -> NSTableRowView? { SelectionRow() }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !isUpdating, let tree else { return }
            model.selection = (tree.item(atRow: tree.selectedRow) as? Ref)?.id
        }

        func outlineViewItemDidCollapse(_ n: Notification) {
            guard !isUpdating, snapshot?.filtering == false, let ref = n.userInfo?["NSObject"] as? Ref else { return }
            collapsed.insert(ref.id)
        }

        func outlineViewItemDidExpand(_ n: Notification) {
            guard !isUpdating, snapshot?.filtering == false, let ref = n.userInfo?["NSObject"] as? Ref else { return }
            collapsed.remove(ref.id)
        }

        // MARK: Context menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            menu.autoenablesItems = false
            guard let tree, let item = item(tree.item(atRow: tree.clickedRow)) else { return }
            func add(_ title: String, enabled: Bool = true, _ action: Selector?) {
                let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
                entry.target = self
                entry.representedObject = item.id
                entry.isEnabled = enabled
                menu.addItem(entry)
            }
            if item.kind != .folder {
                add("Connect", #selector(connectItem))
                add(item.isFavorite ? "Remove from Favorites" : "Add to Favorites", #selector(favoriteItem))
                menu.addItem(.separator())
            }
            // Editing arrives in milestone 2.
            add("Edit…", enabled: false, nil)
            add("Duplicate", enabled: false, nil)
            add("Delete…", enabled: false, nil)
        }

        @objc private func connectItem(_ sender: NSMenuItem) { (sender.representedObject as? String).map(model.connect) }
        @objc private func favoriteItem(_ sender: NSMenuItem) {
            if let id = sender.representedObject as? String { model.catalog.toggleFavorite(id) }
        }
    }

    /// Draws its own selection, because the system one assumes an opaque sidebar.
    final class SelectionRow: NSTableRowView {
        override var isEmphasized: Bool { get { false } set {} }
        override func drawSelection(in dirtyRect: NSRect) {
            NSColor.controlTextColor.withAlphaComponent(0.16).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 10, dy: 0), xRadius: 9, yRadius: 9).fill()
        }
    }

    final class RowView: NSTableCellView {
        private let badges = NSStackView()

        init(identifier: NSUserInterfaceItemIdentifier) {
            super.init(frame: .zero)
            self.identifier = identifier
            let icon = NSImageView(), label = NSTextField(labelWithString: "")
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            badges.spacing = 5
            for view in [icon, label, badges] {
                view.translatesAutoresizingMaskIntoConstraints = false
                addSubview(view)
            }
            imageView = icon
            textField = label
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
                icon.widthAnchor.constraint(equalToConstant: 18),
                label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
                badges.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 6),
                badges.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            ] + [icon, label, badges].map { $0.centerYAnchor.constraint(equalTo: centerYAnchor) })
        }

        required init?(coder: NSCoder) { nil }

        func show(_ item: Item, connected: Bool) {
            let symbol = switch item.kind { case .folder: "folder"; case .rdp: "display"; case .ssh: "terminal" }
            imageView?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: item.kind.rawValue)
            imageView?.contentTintColor = .labelColor
            textField?.stringValue = item.name
            textField?.textColor = .labelColor
            textField?.font = .systemFont(ofSize: 13, weight: item.kind == .folder ? .semibold : .medium)
            toolTip = item.host.isEmpty ? nil : item.host
            badges.arrangedSubviews.forEach { $0.removeFromSuperview() }
            if item.hasSecurityException { badge("exclamationmark.triangle.fill", "Security exception: NLA is off", .systemOrange) }
            if item.isFavorite { badge("star.fill", "Favorite", .secondaryLabelColor) }
            if connected { badge("circle.fill", "Session open", .systemGreen, size: 8) }
        }

        private func badge(_ symbol: String, _ label: String, _ color: NSColor, size: CGFloat = 11) {
            guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
                .withSymbolConfiguration(.init(pointSize: size, weight: .semibold)) else { return }
            let view = NSImageView(image: image)
            view.contentTintColor = color
            view.toolTip = label
            badges.addArrangedSubview(view)
        }
    }
}
