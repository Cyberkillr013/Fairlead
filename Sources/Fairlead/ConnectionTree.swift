import SwiftUI
import AppKit
import FairleadKit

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
        tree.autoresizesOutlineColumn = false
        tree.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tree.headerView = nil
        tree.style = .inset // .sourceList brings its own backdrop and dims text
        tree.backgroundColor = .clear
        tree.rowHeight = 26
        tree.indentationPerLevel = 14
        tree.setAccessibilityLabel("Connections")
        tree.dataSource = context.coordinator
        tree.delegate = context.coordinator
        tree.target = context.coordinator
        tree.action = #selector(Coordinator.singleClicked)
        tree.doubleAction = #selector(Coordinator.activateClicked)
        tree.onReturn = { [weak c = context.coordinator] in c?.activate(row: tree.selectedRow) }
        let menu = NSMenu()
        menu.delegate = context.coordinator
        tree.menu = menu
        context.coordinator.tree = tree
        context.coordinator.register(tree)
        tree.onDelete = { [weak model] in model?.deleting = model?.selectedItem }

        let scroll = NSScrollView()
        scroll.documentView = tree
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.update(.init(items: model.library.items, visible: model.visibleIDs,
                                         open: model.connectedIDs, filtering: model.isFiltering,
                                         colors: model.library.tabColors(), look: Style.shared.look, font: Style.shared.choice.appFont, size: Style.shared.choice.textSize),
                                   selection: model.selection)
    }

    final class TreeView: NSOutlineView {
        var onReturn: () -> Void = {}
        var onDelete: () -> Void = {}
        override func keyDown(with event: NSEvent) {
            switch event.keyCode {
            case 36, 76: onReturn()
            case 51, 117: onDelete()
            default: super.keyDown(with: event)
            }
        }
        override var mouseDownCanMoveWindow: Bool { false }
    }

    /// Outline views compare items by identity, so each id keeps one object.
    final class Ref: NSObject {
        let id: String
        init(_ id: String) { self.id = id }
    }

    struct Snapshot: Equatable {
        var items: [Item], visible: Set<String>, open: Set<String>, filtering: Bool
        var colors: [String: RGB], look: Look, font: AppFont, size: AppTextSize
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
        let model: AppModel
        weak var tree: TreeView?
        private var snapshot: Snapshot?
        private var refs: [String: Ref] = [:]
        private var byID: [String: Item] = [:]
        private var byParent: [String?: [Item]] = [:]
        private var collapsed: Set<String> = []
        private var isUpdating = false
        private var shownSelection: String?

        init(model: AppModel) { self.model = model }

        func update(_ new: Snapshot, selection: String?) {
            guard let tree else { return }
            isUpdating = true
            defer { isUpdating = false }
            if new != snapshot {
                snapshot = new
                let height: CGFloat = new.size == .large ? 30 : 26
                if tree.rowHeight != height { tree.rowHeight = height }
                byID = Dictionary(uniqueKeysWithValues: new.items.map { ($0.id, $0) })
                byParent = Dictionary(grouping: new.items.filter { new.visible.contains($0.id) }, by: \.parent)
                refs = refs.filter { byID[$0.key] != nil }
                tree.reloadData()
                expand(nil)
                tree.sizeLastColumnToFit()
            }
            if selection != shownSelection {
                shownSelection = selection
                if let selection { reveal(selection) }
            }
            let row = selection.flatMap { refs[$0] }.map { tree.row(forItem: $0) } ?? -1
            if row != tree.selectedRow {
                if row >= 0 { tree.selectRowIndexes([row], byExtendingSelection: false) } else { tree.deselectAll(nil) }
            }
        }

        /// Opens the folders around an item that something else selected.
        private func reveal(_ id: String) {
            guard let tree, snapshot?.visible.contains(id) == true else { return }
            var folders: [String] = [], next = byID[id]?.parent
            while let folder = next, !folders.contains(folder) { folders.append(folder); next = byID[folder]?.parent }
            for folder in folders.reversed() {
                collapsed.remove(folder)
                tree.expandItem(ref(folder))
            }
            let row = tree.row(forItem: ref(id))
            if row >= 0 { tree.scrollRowToVisible(row) }
        }

        private func expand(_ parent: String?) {
            guard let snapshot, let tree else { return }
            for child in children(parent) where child.kind == .folder && (snapshot.filtering || !collapsed.contains(child.id)) {
                tree.expandItem(ref(child.id))
                expand(child.id)
            }
        }

        private func children(_ parent: String?) -> [Item] { byParent[parent] ?? [] }

        private func ref(_ id: String) -> Ref {
            if let ref = refs[id] { return ref }
            let ref = Ref(id)
            refs[id] = ref
            return ref
        }

        private func item(_ any: Any?) -> Item? { (any as? Ref).flatMap { byID[$0.id] } }

        func activate(row: Int) {
            guard let tree, row >= 0, let ref = tree.item(atRow: row), let item = item(ref) else { return }
            if item.kind != .folder { model.connect(item.id) }
            else if tree.isItemExpanded(ref) { tree.animator().collapseItem(ref) }
            else { tree.animator().expandItem(ref) }
        }

        @objc func activateClicked() {
            // With "single click connects", the first click of the two already did.
            if Setting.singleClickConnects.value, let row = tree?.clickedRow, row >= 0, item(tree?.item(atRow: row))?.isFolder == false { return }
            activate(row: tree?.clickedRow ?? -1)
        }

        @objc func singleClicked() {
            guard let tree, tree.clickedRow >= 0, let item = item(tree.item(atRow: tree.clickedRow)), !item.isFolder else { return }
            if Setting.singleClickConnects.value { model.connect(item.id) }
            else if Setting.singleClickSwitches.value, model.layout.openTabs.contains(item.id) { model.layout.open(item.id) }
        }

        // MARK: Data source

        func outlineView(_ view: NSOutlineView, numberOfChildrenOfItem any: Any?) -> Int { children((any as? Ref)?.id).count }
        func outlineView(_ view: NSOutlineView, child index: Int, ofItem any: Any?) -> Any { ref(children((any as? Ref)?.id)[index].id) }
        func outlineView(_ view: NSOutlineView, isItemExpandable any: Any) -> Bool { item(any)?.kind == .folder }
        func outlineView(_ view: NSOutlineView, typeSelectStringFor column: NSTableColumn?, item any: Any) -> String? { item(any)?.name }

        // MARK: Drag and drop

        private static let dragType = NSPasteboard.PasteboardType("local.fairlead.item")

        func outlineView(_ view: NSOutlineView, pasteboardWriterForItem any: Any) -> (any NSPasteboardWriting)? {
            // While a search hides items, "between these two" would be a guess.
            guard snapshot?.filtering == false, let item = item(any) else { return nil }
            let entry = NSPasteboardItem()
            entry.setString(item.id, forType: Self.dragType)
            return entry
        }

        func outlineView(_ view: NSOutlineView, validateDrop info: any NSDraggingInfo, proposedItem any: Any?, proposedChildIndex index: Int) -> NSDragOperation {
            guard let id = dragged(info), byID[id] != nil else { return [] }
            var folder = item(any)
            if let target = folder, target.kind != .folder {
                // Dropping on a connection means the folder it is in.
                folder = target.parent.flatMap { byID[$0] }
                view.setDropItem(folder.map { ref($0.id) }, dropChildIndex: NSOutlineViewDropOnItemIndex)
            }
            if let folder, model.library.isInside(folder.id, id) { return [] }
            return .move
        }

        func outlineView(_ view: NSOutlineView, acceptDrop info: any NSDraggingInfo, item any: Any?, childIndex index: Int) -> Bool {
            guard let id = dragged(info) else { return false }
            let folder = item(any)?.id
            // The next sibling that isn't the dragged item itself; none means "at the end".
            let before = index < 0 ? nil : children(folder).dropFirst(index).first { $0.id != id }?.id
            return model.attempt("Couldn't move it") { try model.library.move(id, into: folder, before: before) }
        }

        /// Only accepts drags that started in this tree.
        private func dragged(_ info: any NSDraggingInfo) -> String? {
            guard info.draggingSource as? NSOutlineView === tree else { return nil }
            return info.draggingPasteboard.string(forType: Self.dragType)
        }

        func register(_ tree: NSOutlineView) {
            tree.registerForDraggedTypes([Self.dragType])
            tree.setDraggingSourceOperationMask(.move, forLocal: true)
            tree.setDraggingSourceOperationMask([], forLocal: false)
        }

        // MARK: Delegate

        func outlineView(_ view: NSOutlineView, viewFor column: NSTableColumn?, item any: Any) -> NSView? {
            guard let item = item(any), let snapshot else { return nil }
            let id = NSUserInterfaceItemIdentifier("row")
            let cell = view.makeView(withIdentifier: id, owner: nil) as? RowView ?? RowView(identifier: id)
            cell.show(item, connected: snapshot.open.contains(item.id), color: snapshot.colors[item.id].map { $0.readable(on: snapshot.look.tint, atLeast: 3) })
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
            func add(_ title: String, _ action: Selector) {
                let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
                entry.target = self
                entry.representedObject = item.id
                menu.addItem(entry)
            }
            if item.kind == .folder {
                add("New Connection…", #selector(newConnection))
                add("New Folder…", #selector(newFolder))
                menu.addItem(.separator())
            } else {
                add("Connect", #selector(connectItem))
                if !item.macAddress.isEmpty { add("Wake", #selector(wakeItem)) }
                addTools(to: menu, for: item)
                add(item.favorite ? "Remove from Favorites" : "Add to Favorites", #selector(favoriteItem))
                menu.addItem(.separator())
            }
            add("Edit…", #selector(editItem))
            if item.kind != .folder { add("Duplicate", #selector(duplicateItem)) }
            add("Delete…", #selector(deleteItem))
        }

        private func addTools(to menu: NSMenu, for item: Item) {
            let entry = NSMenuItem(title: "Run External Tool", action: nil, keyEquivalent: ""), list = NSMenu()
            for tool in model.tools.store.tools {
                let choice = NSMenuItem(title: tool.name, action: #selector(runTool), keyEquivalent: "")
                choice.target = self
                choice.representedObject = [item.id, tool.name]
                list.addItem(choice)
            }
            guard list.numberOfItems > 0 else { return }
            entry.submenu = list
            menu.addItem(entry)
        }

        @objc private func runTool(_ sender: NSMenuItem) {
            guard let choice = sender.representedObject as? [String], choice.count == 2 else { return }
            model.runTool(choice[1], for: choice[0])
        }

        private func id(_ sender: NSMenuItem) -> String { sender.representedObject as? String ?? "" }
        @objc private func connectItem(_ sender: NSMenuItem) { model.connect(id(sender)) }
        @objc private func favoriteItem(_ sender: NSMenuItem) { model.toggleFavorite(id(sender)) }
        @objc private func wakeItem(_ sender: NSMenuItem) { byID[id(sender)].map(model.wake) }
        @objc private func editItem(_ sender: NSMenuItem) { model.editing = byID[id(sender)] }
        @objc private func duplicateItem(_ sender: NSMenuItem) { model.duplicate(id(sender)) }
        @objc private func deleteItem(_ sender: NSMenuItem) { model.deleting = byID[id(sender)] }
        @objc private func newConnection(_ sender: NSMenuItem) { model.editing = Item(new: .rdp, parent: id(sender)) }
        @objc private func newFolder(_ sender: NSMenuItem) { model.editing = Item(new: .folder, parent: id(sender)) }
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

        func show(_ item: Item, connected: Bool, color: RGB?) {
            let symbol = item.icon?.symbol ?? item.kind.symbol
            imageView?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: item.kind.title)
            imageView?.contentTintColor = color.map { NSColor($0) } ?? .labelColor
            textField?.stringValue = item.name
            textField?.textColor = .labelColor
            textField?.font = .app(weight: item.kind == .folder ? .semibold : .medium)
            toolTip = item.host.isEmpty ? nil : item.host
            badges.arrangedSubviews.forEach { $0.removeFromSuperview() }
            if item.hasSecurityException { badge("exclamationmark.triangle.fill", "Security exception", .systemOrange) }
            if item.isUnencrypted { badge("lock.open.fill", "\(item.kind.title) isn't encrypted", .systemOrange) }
            if item.favorite { badge("star.fill", "Favorite", .secondaryLabelColor) }
            if connected { badge("circle.fill", "Connected", .systemGreen, size: 8) }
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
