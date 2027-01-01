/// Which sessions are open, and in which of the (at most two) side-by-side panes.
public struct SessionLayout: Equatable, Sendable {
    public struct Pane: Equatable, Sendable {
        public fileprivate(set) var tabs: [String]
        public fileprivate(set) var active: String?
    }

    public private(set) var panes: [Pane] = [Pane(tabs: [], active: nil)]
    public private(set) var focused = 0

    public init() {}

    public var isSplit: Bool { panes.count == 2 }
    public var activeTab: String? { panes[focused].active }
    public var openTabs: [String] { panes.flatMap(\.tabs) }
    public var canSplit: Bool { isSplit || panes[0].tabs.count > 1 }

    public mutating func focus(_ pane: Int) {
        if panes.indices.contains(pane) { focused = pane }
    }

    /// Opens a tab in the focused pane, or shows it where it already is.
    public mutating func open(_ id: String, nextToActive: Bool = false) {
        if let pane = panes.firstIndex(where: { $0.tabs.contains(id) }) {
            focused = pane
        } else if nextToActive, let active = activeTab, let i = panes[focused].tabs.firstIndex(of: active) {
            panes[focused].tabs.insert(id, at: i + 1)
        } else {
            panes[focused].tabs.append(id)
        }
        panes[focused].active = id
    }

    public mutating func close(_ id: String) {
        guard let pane = panes.firstIndex(where: { $0.tabs.contains(id) }) else { return }
        remove(id, from: pane)
        collapseEmptyPane()
    }

    /// Splits the active tab off to the right, or merges both panes back into one.
    public mutating func toggleSplit() {
        if isSplit {
            let active = activeTab
            panes = [Pane(tabs: openTabs, active: active)]
            focused = 0
        } else if let active = activeTab, panes[0].tabs.count > 1 {
            remove(active, from: 0)
            panes.append(Pane(tabs: [active], active: active))
            focused = 1
        }
    }

    public mutating func moveToOtherPane(_ id: String) {
        guard let from = panes.firstIndex(where: { $0.tabs.contains(id) }) else { return }
        if !isSplit {
            guard panes[0].tabs.count > 1 else { return }
            panes[0].active = id
            toggleSplit()
            return
        }
        let to = 1 - from
        remove(id, from: from)
        panes[to].tabs.append(id)
        panes[to].active = id
        focused = to
        collapseEmptyPane()
    }

    public mutating func cycle(by step: Int) {
        let tabs = panes[focused].tabs
        guard let active = activeTab, let i = tabs.firstIndex(of: active) else { return }
        panes[focused].active = tabs[((i + step) % tabs.count + tabs.count) % tabs.count]
    }

    private mutating func remove(_ id: String, from pane: Int) {
        guard let i = panes[pane].tabs.firstIndex(of: id) else { return }
        panes[pane].tabs.remove(at: i)
        if panes[pane].active == id {
            let tabs = panes[pane].tabs
            panes[pane].active = tabs.isEmpty ? nil : tabs[min(i, tabs.count - 1)]
        }
    }

    private mutating func collapseEmptyPane() {
        guard isSplit, let empty = panes.firstIndex(where: { $0.tabs.isEmpty }) else { return }
        panes.remove(at: empty)
        focused = 0
    }
}
