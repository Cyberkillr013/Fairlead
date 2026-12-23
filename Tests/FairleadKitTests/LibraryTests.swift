import Foundation
import Testing
import FairleadKit

private final class MemoryVault: PasswordVault, @unchecked Sendable {
    var secrets: [String: String] = [:]
    var fails = false
    private func check() throws { if fails { throw KeychainError(status: -25293) } }
    func password(for id: String) throws -> String? { try check(); return secrets[id] }
    func setPassword(_ password: String, for id: String) throws { try check(); secrets[id] = password }
    func deletePassword(for id: String) throws { try check(); secrets[id] = nil }
    func storedIDs() throws -> Set<String> { try check(); return Set(secrets.keys) }
}

@MainActor private struct Fixture {
    let file = FileManager.default.temporaryDirectory.appending(path: "fairlead-test-\(UUID())/connections.json")
    let vault = MemoryVault()
    let library: Library

    init() throws { library = try Library(path: file.path, vault: vault) }
    func text() throws -> String { try String(contentsOf: file, encoding: .utf8) }
    func mode(_ id: String) -> String { library.resolve(.password, for: id).value }
}

private let fakePassword = "Fake-Passw0rd-42"

@MainActor @Suite struct LibraryTests {
    @Test func passwordGoesToVaultAndNeverToFile() throws {
        let f = try Fixture()
        let id = try f.library.save(Item(new: .rdp, name: "a", host: "a.example"), password: .set(fakePassword))
        #expect(f.vault.secrets == [id: fakePassword])
        #expect(f.mode(id) == PasswordMode.saved)
        #expect(try !f.text().contains(fakePassword))
        #expect(try Library(path: f.file.path, vault: f.vault).items == f.library.items)
    }

    @Test func refusedPasswordIsNotReportedAsSaved() throws {
        let f = try Fixture()
        let id = try f.library.save(Item(new: .rdp, name: "a", host: "a.example"))
        f.vault.fails = true
        #expect(throws: KeychainError.self) { try f.library.save(f.library[id]!, password: .set(fakePassword)) }
        #expect(f.mode(id) == PasswordMode.ask)
        #expect(throws: KeychainError.self) { try f.library.save(Item(new: .rdp, name: "b", host: "b.example"), password: .set(fakePassword)) }
        #expect(f.library.items.map(\.name) == ["a"], "a new item whose password failed is not left behind")
    }

    @Test func invalidEditKeepsOldPassword() throws {
        let f = try Fixture()
        let id = try f.library.save(Item(new: .rdp, name: "a", host: "a.example"), password: .set("old"))
        var bad = f.library[id]!
        bad.host = "-oProxyCommand=id"
        #expect(throws: CoreError.self) { try f.library.save(bad, password: .set("new")) }
        #expect(f.vault.secrets[id] == "old")
        #expect(f.library[id]?.host == "a.example")
    }

    @Test(arguments: [PasswordChange.ask, .inherit]) func removingPasswordClearsVault(_ change: PasswordChange) throws {
        let f = try Fixture()
        let id = try f.library.save(Item(new: .rdp, name: "a", host: "a.example"), password: .set(fakePassword))
        try f.library.save(f.library[id]!, password: change)
        #expect(f.vault.secrets.isEmpty)
        #expect(f.mode(id) == PasswordMode.ask)
    }

    @Test func passwordStateCannotBeFaked() throws {
        let f = try Fixture()
        let id = try f.library.save(Item(new: .rdp, name: "a", host: "a.example", own: [.password: PasswordMode.saved]))
        #expect(f.mode(id) == PasswordMode.ask)
        try f.library.set(.password, to: PasswordMode.saved, for: id)
        #expect(f.mode(id) == PasswordMode.ask)
    }

    @Test func deletingFolderDeletesAllPasswordsInIt() throws {
        let f = try Fixture()
        let folder = try f.library.save(Item(new: .folder, name: "f"), password: .set("one"))
        try f.library.save(Item(new: .ssh, name: "a", host: "a.example", parent: folder), password: .set("two"))
        let keep = try f.library.save(Item(new: .ssh, name: "b", host: "b.example"), password: .set("three"))
        try f.library.setBackupPolicy(BackupPolicy(automatic: false, keep: 5, folder: nil))
        for backup in try f.library.backups() { try f.library.deleteBackup(backup.name) }
        try f.library.delete(folder)
        #expect(f.vault.secrets == [keep: "three"], "without backups, passwords go at once")
    }

    @Test func restoringBringsPasswordsBack() throws {
        let f = try Fixture()
        let folder = try f.library.save(Item(new: .folder, name: "f"))
        let a = try f.library.save(Item(new: .rdp, name: "a", host: "a.example", parent: folder), password: .set(fakePassword))
        try f.library.delete(folder)
        #expect(f.library.items.isEmpty)
        try f.library.restore(f.library.backups()[0].name)
        #expect(f.mode(a) == PasswordMode.saved)
        #expect(f.vault.secrets[a] == fakePassword)
    }

    @Test func deletedPasswordGoesWithItsLastBackup() throws {
        let f = try Fixture()
        let a = try f.library.save(Item(new: .rdp, name: "a", host: "a.example"), password: .set(fakePassword))
        try f.library.delete(a)
        #expect(f.vault.secrets[a] == fakePassword)
        for backup in try f.library.backups() { try f.library.deleteBackup(backup.name) }
        #expect(f.vault.secrets.isEmpty)
    }

    @Test func restoreAsksWhenThePasswordIsGone() throws {
        let f = try Fixture()
        let a = try f.library.save(Item(new: .rdp, name: "a", host: "a.example"), password: .set(fakePassword))
        try f.library.backUpNow()
        try f.library.save(f.library[a]!, password: .inherit)
        try f.library.restore(f.library.backups().first { $0.manual }!.name)
        #expect(f.mode(a) == PasswordMode.ask, "never claims a password that isn't there")
    }

    @Test func aTamperedBackupGetsNoPassword() throws {
        let f = try Fixture()
        let a = try f.library.save(Item(new: .rdp, name: "a", host: "a.example"), password: .set(fakePassword))
        try f.library.backUpNow()
        let name = try #require(f.library.backups().first { $0.manual }?.name)
        let file = URL(filePath: f.library.backupFolder).appending(path: name)
        let text = try String(contentsOf: file, encoding: .utf8)
        try Data(text.replacing("a.example", with: "evil.example").utf8).write(to: file)
        #expect(try f.library.previewRestore(name).newTargets == [
            RestoredTarget(name: "a", isGateway: false, old: "a.example:3389", new: "evil.example:3389")])
        try f.library.restore(name)
        #expect(f.library[a]?.host == "evil.example")
        #expect(f.mode(a) == PasswordMode.ask)
        #expect(try f.library.savedPassword(for: a) == nil)
    }

    @Test func aPasswordStaysWhileTheBackupDiskIsUnplugged() throws {
        let f = try Fixture()
        let a = try f.library.save(Item(new: .rdp, name: "a", host: "a.example"), password: .set(fakePassword))
        let disk = f.file.deletingLastPathComponent().appending(path: "disk").path
        try f.library.setBackupPolicy(BackupPolicy(automatic: false, keep: 5, folder: disk))
        try f.library.delete(a)
        #expect(f.vault.secrets[a] == fakePassword)
    }

    @Test func importPutsPasswordsInTheVaultOnly() throws {
        let f = try Fixture()
        let plan = try ImportFile.open(path: importFixture()).unlock(password: "")
        #expect(plan.passwordCount() == 2)
        #expect(try f.library.importPlan(plan) == 0)
        #expect(Set(f.vault.secrets.values) == ["Fake-Folder-1", "Fake-Own-2"])
        let ids = Dictionary(uniqueKeysWithValues: f.library.items.map { ($0.name, $0.id) })
        #expect(f.library.resolve(.password, for: ids["inherits"]!) == Resolved(value: PasswordMode.saved, sourceId: ids["Site"]))
        #expect(f.vault.secrets[ids["own"]!] == "Fake-Own-2")
        #expect(try !f.text().contains("Fake-"))
    }

    @Test func importWithoutKeychainStillWorksAndSaysSo() throws {
        let f = try Fixture()
        f.vault.fails = true
        #expect(try f.library.importPlan(ImportFile.open(path: importFixture()).unlock(password: "")) == 2)
        #expect(f.library.items.count == 3)
        #expect(f.library.items.allSatisfy { f.mode($0.id) == PasswordMode.ask })
    }

    private func importFixture() -> String {
        URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "Fixtures/fake-import.xml").path
    }

    /// The whole folder, not just one file: connections, backups and anything left behind.
    @Test func noFileEverContainsAPassword() throws {
        let f = try Fixture()
        let folder = try f.library.save(Item(new: .folder, name: "f"), password: .set(fakePassword))
        let a = try f.library.save(Item(new: .rdp, name: "a", host: "a.example", parent: folder), password: .set(fakePassword + "-2"))
        try f.library.backUpNow()
        _ = try f.library.duplicate(a)
        try f.library.delete(a)
        try f.library.restore(f.library.backups()[0].name)

        let root = f.file.deletingLastPathComponent()
        let files = try FileManager.default.subpathsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".json") }
        #expect(files.count >= 3)
        for file in files {
            let bytes = try Data(contentsOf: root.appending(path: file))
            for form in [Data(fakePassword.utf8), Data(fakePassword.utf8).base64EncodedData().dropLast(4)] {
                #expect(bytes.range(of: form) == nil, "\(file)")
            }
        }
    }

    @Test func inheritedPasswordPointsAtFolder() throws {
        let f = try Fixture()
        let folder = try f.library.save(Item(new: .folder, name: "f"), password: .set(fakePassword))
        let a = try f.library.save(Item(new: .rdp, name: "a", host: "a.example", parent: folder))
        #expect(f.library.resolve(.password, for: a) == Resolved(value: PasswordMode.saved, sourceId: folder))
    }

    @Test func duplicateCopiesPasswordOnlyIfKeychainAllows() throws {
        let f = try Fixture()
        let id = try f.library.save(Item(new: .rdp, name: "a", host: "a.example"), password: .set(fakePassword))
        let copy = try f.library.duplicate(id)
        #expect(f.vault.secrets[copy] == fakePassword)
        #expect(f.mode(copy) == PasswordMode.saved)
        f.vault.fails = true
        #expect(f.mode(try f.library.duplicate(id)) == PasswordMode.ask)
    }

    @Test func gatewayPasswordHasItsOwnEntry() throws {
        let f = try Fixture()
        let folder = try f.library.save(Item(new: .folder, name: "f"), gatewayPassword: .set("Fake-Gateway"))
        let a = try f.library.save(Item(new: .rdp, name: "a", host: "a.example", parent: folder), password: .set(fakePassword))
        #expect(f.vault.secrets == ["\(folder).gateway": "Fake-Gateway", a: fakePassword])
        #expect(try f.library.savedPassword(for: a) == fakePassword)
        #expect(try f.library.savedPassword(.gatewayPassword, for: a) == "Fake-Gateway")
        #expect(try f.library.savedPassword(for: folder) == nil)
        #expect(try !f.text().contains("Fake-Gateway"))

        try f.library.set(.gatewayPassword, to: PasswordMode.saved, for: a)
        #expect(f.library.resolve(.gatewayPassword, for: a).sourceId == folder, "the state can't be faked")
        try f.library.save(f.library[a]!, gatewayPassword: .set("Fake-Own"))
        try f.library.save(f.library[a]!, password: .ask)
        #expect(f.vault.secrets == ["\(folder).gateway": "Fake-Gateway", "\(a).gateway": "Fake-Own"])
    }

    @Test func gatewayPasswordIsCopiedRestoredAndRemoved() throws {
        let f = try Fixture()
        let a = try f.library.save(Item(new: .rdp, name: "a", host: "a.example"), password: .set("one"), gatewayPassword: .set("two"))
        let copy = try f.library.duplicate(a)
        #expect(f.vault.secrets[copy] == "one" && f.vault.secrets["\(copy).gateway"] == "two")

        try f.library.delete(copy)
        try f.library.restore(f.library.backups()[0].name)
        #expect(f.library.resolve(.gatewayPassword, for: copy).value == PasswordMode.saved)
        f.vault.secrets["\(copy).gateway"] = nil
        try f.library.backUpNow()
        try f.library.restore(f.library.backups().first { $0.manual }!.name)
        #expect(f.library.resolve(.gatewayPassword, for: copy).value == PasswordMode.ask)
        #expect(f.mode(copy) == PasswordMode.saved)

        try f.library.delete(copy)
        try f.library.delete(a)
        for backup in try f.library.backups() { try f.library.deleteBackup(backup.name) }
        #expect(f.vault.secrets.isEmpty)
    }

    @Test func aNewItemIsNotKeptWhenItsPasswordsAreRefused() throws {
        let f = try Fixture()
        f.vault.fails = true
        #expect(throws: KeychainError.self) {
            try f.library.save(Item(new: .rdp, name: "a", host: "a.example"), gatewayPassword: .set("Fake-Gateway"))
        }
        #expect(f.library.items.isEmpty)
    }

    @Test func importedSettingsWaitForAReview() throws {
        let f = try Fixture()
        var item = Item(new: .ssh, name: "a", host: "a.example", own: [.openingCommand: "uptime"])
        item.needsReview = true
        let id = try f.library.save(item)
        #expect(try f.library.effective(for: id)[.openingCommand] == "")
        #expect(f.library.pendingReview(for: id) == [PendingSetting(
            field: .openingCommand, value: "uptime", sourceId: id, sourceName: "a", sourceIsFolder: false)])
        let shown = f.library.pendingReview(for: id)
        try f.library.set(.openingCommand, to: "evil", for: id)
        #expect(throws: CoreError.self) { try f.library.markReviewed(id, shown: shown) }
        try f.library.set(.openingCommand, to: "uptime", for: id)
        try f.library.markReviewed(id, shown: shown)
        #expect(try f.library.effective(for: id)[.openingCommand] == "uptime")
        #expect(f.library[id]?.needsReview == false)
    }

    @Test func everySettingHasATitleAndReadableChoices() {
        let fields = settingGroups(kind: .folder).flatMap(\.fields)
        #expect(Set(fields.map(\.title)).count == fields.count)
        for field in fields {
            for choice in field.choices ?? [] { #expect(field.display(choice) != choice, "\(field) \(choice)") }
        }
        #expect(Field.resolution.display("1024x768") == "1024 × 768")
        #expect(fieldsFor(kind: .rdp) == [.username, .domain, .password, .clipboard, .resolution], "the panel stays short")
        #expect(Set(Icon.allCases.map(\.symbol)).count == 24)
    }

    @Test func passwordsDoNotPrint() {
        let change = PasswordChange.set(fakePassword)
        var dumped = ""
        dump(change, to: &dumped)
        #expect(!"\(change) \(String(reflecting: change)) \(dumped)".contains(fakePassword))
    }

    @Test func damagedFileIsReported() throws {
        let f = try Fixture()
        try f.library.save(Item(new: .rdp, name: "a", host: "a.example"))
        try Data("{".utf8).write(to: f.file)
        #expect(throws: CoreError.self) { try Library(path: f.file.path, vault: f.vault) }
        #expect(try f.text() == "{")
    }
}

/// Uses the real login keychain with a throwaway service name and a fake password.
@Suite struct KeychainTests {
    @Test func roundTrip() throws {
        let vault = KeychainVault(service: "local.fairlead.tests.\(UUID())")
        let id = "test-item"
        defer { try? vault.deletePassword(for: id) }
        #expect(try vault.password(for: id) == nil)
        try vault.setPassword(fakePassword, for: id)
        #expect(try vault.password(for: id) == fakePassword)
        #expect(try vault.storedIDs() == [id])
        try vault.setPassword("Fake-ünïcode-✓", for: id)
        #expect(try vault.password(for: id) == "Fake-ünïcode-✓")
        try vault.deletePassword(for: id)
        #expect(try vault.password(for: id) == nil)
        try vault.deletePassword(for: id)
    }
}
