import Foundation
import Testing
@testable import FairleadKit

private final class MemoryVault: PasswordVault, @unchecked Sendable {
    var secrets: [String: String] = [:]
    var fails = false
    func password(for id: String) throws -> String? { secrets[id] }
    func setPassword(_ password: String, for id: String) throws {
        if fails { throw KeychainError(status: -25293) }
        secrets[id] = password
    }
    func deletePassword(for id: String) throws { secrets[id] = nil }
    func storedIDs() throws -> Set<String> { Set(secrets.keys) }
}

private let secret = "Fake-Default-Passw0rd"

@MainActor private final class Fixture {
    /// A path, so that nothing is left in ~/Library/Preferences.
    let suite = FileManager.default.temporaryDirectory.appending(path: "fairlead-test-\(UUID())").path, vault = MemoryVault(), store: UserDefaults, signIn: DefaultSignIn
    init() {
        store = UserDefaults(suiteName: suite)!
        signIn = DefaultSignIn(vault: vault, store: store)
    }
    isolated deinit { store.removePersistentDomain(forName: suite) }
}

@MainActor @Suite struct AppSettingsTests {
    @Test func defaultPasswordIsOnlyInTheVault() throws {
        let f = Fixture()
        f.store.set("tester", forKey: Setting.defaultUsername.name)
        let folder = FileManager.default.temporaryDirectory.appending(path: "fairlead-test-\(UUID())")
        let library = try Library(path: folder.appending(path: "connections.json").path, vault: f.vault)
        try library.save(Item(new: .ssh, name: "a", host: "a.example"))
        try f.signIn.setPassword(secret)
        try library.backUpNow()
        try library.removeUnusedPasswords()

        #expect(f.vault.secrets == [DefaultSignIn.vaultKey: secret], "and cleaning up unused passwords leaves it alone")
        #expect(f.signIn.hasPassword)
        #expect(!"\(f.store.persistentDomain(forName: f.suite) ?? [:])".contains(secret))
        let files = try #require(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]))
        var seen = 0
        for case let file as URL in files where try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
            seen += 1
            #expect(try Data(contentsOf: file).range(of: Data(secret.utf8)) == nil)
        }
        #expect(seen >= 2, "the connections and a backup")

        try f.signIn.removePassword()
        #expect(f.vault.secrets.isEmpty && !f.signIn.hasPassword)
    }

    @Test func refusedPasswordIsNotReportedAsSaved() {
        let f = Fixture()
        f.vault.fails = true
        #expect(throws: KeychainError.self) { try f.signIn.setPassword(secret) }
        #expect(!f.signIn.hasPassword)
    }

    @Test func noItemCanPointAtTheDefaultPassword() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "fairlead-test-\(UUID())/connections.json")
        let library = try Library(path: folder.path, vault: MemoryVault())
        let id = try library.save(Item(new: .ssh, name: "a", host: "a.example"))
        let text = try String(contentsOf: folder, encoding: .utf8)
        try text.replacing(id, with: DefaultSignIn.vaultKey).write(to: folder, atomically: true, encoding: .utf8)
        #expect(throws: CoreError.self) { try Library(path: folder.path, vault: MemoryVault()) }
    }

    @Test func defaultsOnlyFillGaps() throws {
        let f = Fixture()
        f.store.set("tester", forKey: Setting.defaultUsername.name)
        f.store.set("CORP", forKey: Setting.defaultDomain.name)
        try f.signIn.setPassword(secret)
        let filled = f.signIn.filling([.username: "", .domain: ""]) { _ in false }
        #expect(filled == [.username: "tester", .domain: "CORP"])
        #expect(f.signIn.filling([.username: "", .domain: "LAB"]) { _ in true } == [.username: "", .domain: "LAB"], "empty on purpose stays empty")
        #expect(try f.signIn.password(user: "tester", kind: .rdp) { _ in false } == secret)
        for kind in connectionKinds() {
            #expect(try f.signIn.password(user: "tester", kind: kind) { _ in false } == (kind.isEncrypted ? secret : nil), "never sent where others can read it")
        }
    }

    @Test func everyKindCanBeAQuickConnection() {
        #expect(QuickConnectKind.allCases.map(\.kind) == connectionKinds())
        #expect(Set(connectionKinds().map(\.symbol)).count == connectionKinds().count)
    }

    @Test(arguments: [Field.username, .password, .domain]) func defaultPasswordStaysWithItsUsername(_ own: Field) throws {
        let f = Fixture()
        f.store.set("tester", forKey: Setting.defaultUsername.name)
        try f.signIn.setPassword(secret)
        #expect(try f.signIn.password(user: "tester", kind: .rdp) { $0 == own } == nil)
        #expect(try f.signIn.password(user: "root", kind: .ssh) { _ in false } == nil, "the session began with another username")
        f.store.set("", forKey: Setting.defaultUsername.name)
        #expect(try f.signIn.password(user: "", kind: .ssh) { _ in false } == nil)
    }

    @Test func badPreferencesAreIgnored() {
        let f = Fixture()
        f.store.set("-oProxyCommand=id", forKey: Setting.defaultUsername.name)
        #expect(f.signIn.username.isEmpty)
        f.store.set("a\nb", forKey: Setting.defaultDomain.name)
        #expect(f.signIn.domain.isEmpty)
        f.store.set("sometimes", forKey: Setting.confirmQuit.name)
        #expect(Setting.confirmQuit.value(in: f.store) == .connected)
        f.store.set(99_999, forKey: Setting.connectionTimeout.name)
        #expect(Setting.connectionTimeout.value(in: f.store) == 120)
        f.store.set(-4, forKey: Setting.reconnectSeconds.name)
        #expect(Setting.reconnectSeconds.value(in: f.store) == 0)
    }

    @Test func timeoutGivesWayToTheUsersOwn() {
        #expect(addingTimeout(30, to: ["Compression=yes"]) == ["Compression=yes", "ConnectTimeout=30"])
        #expect(addingTimeout(30, to: ["ConnectTimeout=5"]) == ["ConnectTimeout=5"])
    }

    @Test func newTabNextToCurrent() {
        var layout = SessionLayout()
        for id in ["a", "b", "c"] { layout.open(id) }
        layout.open("a")
        layout.open("d", nextToActive: true)
        #expect(layout.openTabs == ["a", "d", "b", "c"])
        #expect(layout.activeTab == "d")
        layout.open("c", nextToActive: true)
        #expect(layout.openTabs == ["a", "d", "b", "c"], "an open one only comes to the front")
        layout.open("e")
        #expect(layout.openTabs.last == "e")
    }
}
