import Foundation
import Testing
@testable import FairleadKit

private let sampleKey = HostKey(algorithm: "ssh-ed25519", key: "AAAA", fingerprint: "", sinceMs: nil)

@Suite struct SSHTests {
    @Test func argumentsAreSeparateAndHostComesLast() {
        let target = SSHTarget(host: "a.example", port: 2222, user: "o'neil; touch $(x)")
        for arguments in [
            SSHCommand.session(target, key: sampleKey, knownHosts: "/x/pinned"),
            SSHCommand.probe(target, prefer: sampleKey, knownHosts: "/x/seen"),
        ] {
            #expect(arguments.suffix(2) == ["--", "a.example"])
            #expect(arguments.filter { $0 == "--" }.count == 1)
            let port = arguments.firstIndex(of: "-p")
            #expect(port.map { arguments[$0 + 1] } == "2222")
            // Before the address there are only "-o", "Name=value" pairs.
            let options = arguments.prefix(upTo: port ?? 0)
            #expect(options.count.isMultiple(of: 2) && !options.isEmpty)
            for (i, word) in options.enumerated() {
                #expect(i.isMultiple(of: 2) ? word == "-o" : word.contains(/^[A-Za-z0-9]+=/), "\(word)")
            }
        }
        // The name is one argument, exactly as typed: no shell ever reads it.
        let session = SSHCommand.session(target, key: sampleKey, knownHosts: "/x/pinned")
        #expect(session.firstIndex(of: "-l").map { session[$0 + 1] } == target.user)
        #expect(session.filter { $0.contains("touch") }.count == 1)
        #expect(SSHCommand.program == "/usr/bin/ssh")
    }

    @Test func emptyUserIsLeftToSSH() {
        let arguments = SSHCommand.session(SSHTarget(host: "a.example", port: 22, user: ""), key: sampleKey, knownHosts: "/x")
        #expect(!arguments.contains("-l"))
        #expect(arguments.suffix(4) == ["-p", "22", "--", "a.example"])
    }

    @Test func probeHidesTheUserAndCannotSignIn() {
        let arguments = SSHCommand.probe(SSHTarget(host: "a.example", port: 22, user: "secret-user"), prefer: nil, knownHosts: "/x")
        #expect(!arguments.contains { $0.contains("secret-user") })
        for option in ["BatchMode=yes", "PreferredAuthentications=none", "PubkeyAuthentication=no", "PasswordAuthentication=no",
                       "KbdInteractiveAuthentication=no", "PermitLocalCommand=no"] {
            #expect(arguments.contains(option))
        }
    }

    @Test func environmentIsAShortList() {
        let allowed: Set = ["TERM", "LANG", "PATH", "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "SSH_AUTH_SOCK"]
        #expect(Set(SSHCommand.environment(askpass: nil).keys).isSubset(of: allowed))
    }

    @Test(arguments: [
        "alice@fairlead-host's password: ", "alice@fairlead-host's password:", "DOM\\alice@fairlead-host's password: ",
        "alice@corp.example@fairlead-host's password: ", "(alice@fairlead-host) Password: ", "(alice@fairlead-host) password:",
    ]) func accountPasswordIsRecognised(_ prompt: String) {
        #expect(SSHQuestion(prompt).isAccountPassword)
        #expect(SSHQuestion(prompt).isSecret)
    }

    @Test(arguments: [
        "(otp@127.0.0.1) One-time code: ", "(otp@fairlead-host) One-time code: ", "Enter your password for the prize: ",
        "Password: ", "password:", "",
        // A server's wording always comes after ssh's "(user@host) ".
        "(a@fairlead-host) b@fairlead-host's password: ", "(a@fairlead-host) Password for the prize: ",
        "(a@fairlead-host) Password: Password: ", "Hello (a@fairlead-host) Password: ",
        // Control characters and line breaks, also where a clean-up would remove them.
        "a@fairlead-host's pass\u{1}word: ", "a@fairlead-host's password: \n", "\na@fairlead-host's password: ",
        "(a@fairlead-host) Pass\u{1B}word: ", "(a@fairlead-host) \nPassword: ", "(a@fairlead-host) Password:\r",
        "Hi\na@fairlead-host's password: ", "a@fairlead-host's password: \u{200B}",
        // Key passphrases.
        "Enter passphrase for key '/x/id': ", "Enter passphrase for key 'a@fairlead-host's password: ': ",
        "Enter passphrase for a@fairlead-host's password: ",
        // Another server on the way, such as a jump host.
        "a@jump.example's password: ", "(a@jump.example) Password: ", "a@fairlead-host.example's password: ",
    ]) func otherPromptsAreNotTheAccountPassword(_ prompt: String) {
        #expect(!SSHQuestion(prompt).isAccountPassword)
    }

    @Test func questionTextIsSafeToShow() {
        let text = SSHQuestion("\u{1B}[31mred\u{7}\u{0} code:" + String(repeating: "x", count: 5000)).text
        #expect(text.hasPrefix("[31mred code:"))
        #expect(text.count <= 600)
    }

    @Test func probeErrorsAreCleaned() {
        #expect(HostKeyProbe.explain("") == "The server didn't answer.")
        #expect(HostKeyProbe.explain("first\nssh: \u{1B}[2Jrefused\r\nWarning: later\n") == "ssh: [2Jrefused")
        #expect(HostKeyProbe.explain(String(repeating: "x", count: 5000)).count == 200)
    }

    @Test func privateFolderIsPrivateAndRemoved() throws {
        var folder: PrivateFolder? = try PrivateFolder()
        let path = try #require(folder?.path)
        #expect(try permissions(path) == 0o700)
        _ = try folder?.write("text", to: "file")
        folder = nil
        #expect(!FileManager.default.fileExists(atPath: path))
    }
}

func permissions(_ path: String) throws -> Int {
    try #require(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
}
