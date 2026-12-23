import Testing
@testable import FairleadModel

private let catalog = Catalog([
    Item(id: "top", kind: .folder, name: "Top", own: [.username: "admin", .domain: "CORP"]),
    Item(id: "sub", parent: "top", kind: .folder, name: "Sub", own: [.username: "deploy"]),
    Item(id: "a", parent: "sub", kind: .rdp, name: "Alpha", host: "alpha.example", isFavorite: true),
    Item(id: "b", parent: "top", kind: .ssh, name: "Beta", host: "192.0.2.7", own: [.username: "root"]),
])

@Suite struct InheritanceTests {
    @Test func nearestFolderWins() {
        #expect(catalog.resolve(.username, for: "a") == Resolved(value: "deploy", source: .folder("Sub")))
        #expect(catalog.resolve(.domain, for: "a") == Resolved(value: "CORP", source: .folder("Top")))
    }
    @Test func ownValueWins() {
        #expect(catalog.resolve(.username, for: "b") == Resolved(value: "root", source: .own))
    }
    @Test func fallsBackToDefault() {
        #expect(catalog.resolve(.password, for: "a") == Resolved(value: "Ask every time", source: .appDefault))
    }
    @Test func loopInTreeDoesNotHang() {
        let loop = Catalog([
            Item(id: "x", parent: "y", kind: .folder, name: "X"),
            Item(id: "y", parent: "x", kind: .folder, name: "Y"),
        ])
        #expect(loop.resolve(.username, for: "x").source == .appDefault)
    }
}

@Suite struct SearchTests {
    @Test func matchesNameOrHostAndKeepsFolders() {
        #expect(catalog.visibleIDs(query: "ALPHA", favoritesOnly: false) == ["a", "sub", "top"])
        #expect(catalog.visibleIDs(query: "192.0.2", favoritesOnly: false) == ["b", "top"])
    }
    @Test func favoritesOnly() {
        #expect(catalog.visibleIDs(query: "", favoritesOnly: true) == ["a", "sub", "top"])
        #expect(catalog.visibleIDs(query: "beta", favoritesOnly: true).isEmpty)
    }
    @Test func blankShowsEverything() {
        #expect(catalog.visibleIDs(query: "  ", favoritesOnly: false).count == 4)
    }
}

@Suite struct LayoutTests {
    private func opened(_ ids: String...) -> SessionLayout {
        var l = SessionLayout(); ids.forEach { l.open($0) }; return l
    }
    @Test func openingTwiceKeepsOneTab() {
        let l = opened("a", "b", "a")
        #expect(l.openTabs == ["a", "b"]); #expect(l.activeTab == "a")
    }
    @Test func splitAndMerge() {
        var l = opened("a", "b"); l.toggleSplit()
        #expect(l.panes.map(\.tabs) == [["a"], ["b"]]); #expect(l.focused == 1)
        l.toggleSplit()
        #expect(l.panes.map(\.tabs) == [["a", "b"]]); #expect(l.activeTab == "b")
    }
    @Test func oneTabCannotSplit() {
        var l = opened("a"); l.toggleSplit(); #expect(!l.isSplit); #expect(!l.canSplit)
    }
    @Test func closingLastTabInPaneRemovesPane() {
        var l = opened("a", "b"); l.toggleSplit(); l.close("a")
        #expect(l.panes.map(\.tabs) == [["b"]]); #expect(l.activeTab == "b")
        l.close("b"); #expect(l.activeTab == nil); #expect(l.panes.count == 1)
    }
    @Test func closingActivePicksNeighbour() {
        var l = opened("a", "b", "c"); l.open("b"); l.close("b"); #expect(l.activeTab == "c")
        l.close("c"); #expect(l.activeTab == "a")
    }
    @Test func moveBetweenPanes() {
        var l = opened("a", "b", "c"); l.moveToOtherPane("a")
        #expect(l.panes.map(\.tabs) == [["b", "c"], ["a"]])
        l.moveToOtherPane("a"); #expect(!l.isSplit); #expect(l.activeTab == "a")
    }
    @Test func cycleWraps() {
        var l = opened("a", "b", "c"); l.cycle(by: 1); #expect(l.activeTab == "a")
        l.cycle(by: -1); #expect(l.activeTab == "c")
    }
}

@Suite struct QuickConnectTests {
    @Test(arguments: ["web-01.corp.example", "192.0.2.7", "2001:db8::1", " host "])
    func acceptsHosts(_ s: String) { #expect(QuickConnect(s) != nil) }

    @Test func splitsUser() {
        let q = QuickConnect("CORP\\ops@dc01.example")
        #expect(q?.user == "CORP\\ops"); #expect(q?.host == "dc01.example")
    }
    @Test(arguments: ["", "-oProxyCommand=id", "a@-oProxyCommand=id", "-x@host", "@host", "host;id", "host name", "$(id)", "a/b", "höst", "::", "..."])
    func refusesUnsafe(_ s: String) { #expect(QuickConnect(s) == nil) }
}
