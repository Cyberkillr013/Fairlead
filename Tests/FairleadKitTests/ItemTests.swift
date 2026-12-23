import Testing
import FairleadKit

@Suite struct ItemTests {
    private func completed(_ name: String, _ host: String, _ kind: ItemKind = .rdp) -> [String] {
        let item = Item(new: kind, name: name, host: host).completed()
        return [item.name, item.host]
    }

    @Test func aNameOrAnAddressIsEnough() {
        #expect(completed("server01", "") == ["server01", "server01"])
        #expect(completed("", "192.0.2.10") == ["192.0.2.10", "192.0.2.10"])
        #expect(completed("Mail server", " 192.0.2.10 ") == ["Mail server", "192.0.2.10"])
        #expect(completed(" ", "") == ["", ""])
    }

    @Test func foldersNeedAName() { #expect(completed("Office", "", .folder) == ["Office", ""]) }
}
