import Testing
import FairleadKit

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
