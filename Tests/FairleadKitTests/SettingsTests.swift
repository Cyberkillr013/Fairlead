import Testing
@testable import FairleadKit

@Suite struct SettingsTests {
    private let target = SSHTarget(host: "web.example", port: 22, user: "tester")
    private let key = HostKey(algorithm: "ssh-ed25519", key: "AAAA", fingerprint: "SHA256:x", sinceMs: nil)

    @Test func userOptionsComeAfterOurs() throws {
        let extra = try sshOptionArguments(text: "Compression=yes\nServerAliveInterval=10")
        let arguments = SSHCommand.session(target, key: key, knownHosts: "/k", extra: extra)
        let strict = try #require(arguments.firstIndex(of: "StrictHostKeyChecking=yes"))
        let own = try #require(arguments.firstIndex(of: "Compression=yes"))
        #expect(strict < own)
        #expect(arguments.filter { $0.hasPrefix("ServerAliveInterval") } == ["ServerAliveInterval=10"], "the user's timing replaces our default")
        #expect(arguments.contains("ConnectTimeout=15"))
        #expect(arguments.suffix(2) == ["--", "web.example"])
    }

    @Test(arguments: ["ProxyCommand=id", "StrictHostKeyChecking=no", "stricthostkeychecking=no", "LocalCommand=id", "Include=/x", "ForwardAgent=yes",
                      "Compression=yes\nPermitLocalCommand=yes", "IdentityFile=/a\"b", "RemoteForward=0.0.0.0:80 a.example:80"])
    func dangerousOptionsAreRefused(_ text: String) {
        #expect(throws: CoreError.self) { try sshOptionArguments(text: text) }
    }

    @Test func wakePacket() throws {
        let packet = try #require(WakeOnLAN.packet(for: "00:11:22:aa:bb:cc"))
        #expect(packet.count == 102)
        #expect(packet.prefix(6).allSatisfy { $0 == 0xFF })
        #expect(Array(packet.suffix(6)) == [0x00, 0x11, 0x22, 0xAA, 0xBB, 0xCC])
        for bad in ["", "00:11:22:aa:bb", "00:11:22:aa:bb:zz", "001122aabbcc"] { #expect(WakeOnLAN.packet(for: bad) == nil) }
    }
}
