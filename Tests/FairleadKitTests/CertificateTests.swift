import Foundation
import Testing
@testable import FairleadKit

/// A throwaway authority and certificates from it, made with the system's openssl.
/// Everything, keys included, is in a temporary folder that is removed again.
private final class Authority {
    let folder = FileManager.default.temporaryDirectory.appending(path: "fairlead-certs-\(UUID().uuidString)")
    let root: Data

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Self.openssl(folder, Self.request + ["-x509", "-days", "30", "-subj", "/CN=Fairlead Test CA", "-extensions", "authority",
                                                 "-config", try Self.config(folder, ""), "-keyout", "ca.key", "-out", "ca.txt"])
        root = try Self.der(folder, "ca.txt")
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    private static let request = ["req", "-newkey", "rsa:2048", "-nodes", "-sha256"]

    /// `from` and `to` are YYMMDDHHMMSSZ.
    func issue(_ names: String, from: String? = nil, to: String? = nil) throws -> Data {
        let id = UUID().uuidString, config = try Self.config(folder, names)
        try Self.openssl(folder, Self.request + ["-subj", "/CN=web.example", "-config", config, "-keyout", "\(id).key", "-out", "\(id).csr"])
        try Data().write(to: folder.appending(path: "index"))
        try Data("\(String(UInt32.random(in: 0x1000_0000...0x7FFF_FFFF), radix: 16))\n".utf8).write(to: folder.appending(path: "serial"))
        let dates = (from.map { ["-startdate", $0] } ?? []) + (to.map { ["-enddate", $0] } ?? ["-days", "20"])
        try Self.openssl(folder, ["ca", "-batch", "-notext", "-config", config, "-extensions", "leaf", "-cert", "ca.txt", "-keyfile", "ca.key",
                                  "-in", "\(id).csr", "-out", "\(id).txt"] + dates)
        return try Self.der(folder, "\(id).txt")
    }

    func selfSigned(_ names: String) throws -> Data {
        let id = UUID().uuidString
        try Self.openssl(folder, Self.request + ["-x509", "-days", "20", "-subj", "/CN=web.example", "-extensions", "leaf",
                                                 "-config", try Self.config(folder, names), "-keyout", "\(id).key", "-out", "\(id).txt"])
        return try Self.der(folder, "\(id).txt")
    }

    private static func der(_ folder: URL, _ name: String) throws -> Data {
        try openssl(folder, ["x509", "-in", name, "-outform", "DER", "-out", "\(name).der"])
        return try Data(contentsOf: folder.appending(path: "\(name).der"))
    }

    private static func config(_ folder: URL, _ names: String) throws -> String {
        let name = "\(UUID().uuidString).conf"
        try Data("""
        [req]
        distinguished_name = dn
        [dn]
        [ca]
        default_ca = test
        [test]
        database = index
        serial = serial
        new_certs_dir = .
        default_md = sha256
        policy = any
        [any]
        commonName = supplied
        [authority]
        basicConstraints = critical, CA:TRUE
        keyUsage = critical, keyCertSign
        subjectKeyIdentifier = hash
        [leaf]
        basicConstraints = CA:FALSE
        extendedKeyUsage = serverAuth
        \(names.isEmpty ? "" : "subjectAltName = \(names)")
        """.utf8).write(to: folder.appending(path: name))
        return name
    }

    private static func openssl(_ folder: URL, _ arguments: [String]) throws {
        let process = Process(), log = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/openssl")
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = log
        try process.run()
        let text = String(decoding: log.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "\(text)")
    }
}

@Suite struct CertificateTests {
    private let authority: Authority
    private let list: URL

    init() throws {
        authority = try Authority()
        list = authority.folder.appending(path: "rdp-certificates.json")
    }

    private func open() -> Result<CertificateStore, any Error> {
        Result { try CertificateStore.open(path: list.path) }
    }

    private func isTrusted(_ der: Data, _ host: String) -> Bool {
        CertificateCheck.isTrusted(der: der, host: host, anchors: [authority.root])
    }

    private func judge(_ der: Data, host: String = "web.example", port: UInt16 = 3389, flags: UInt32 = 0,
                       store: Result<CertificateStore, any Error>? = nil, system: Bool = false) -> CertificateAnswer {
        CertificateCheck.judge(der: der, host: host, port: port, flags: flags, store: store ?? open()) { _, _ in system }
    }

    @Test func trustNeedsExactlyThisHost() throws {
        let der = try authority.issue("DNS:web.example,IP:192.0.2.7,IP:2001:db8::7")
        for host in ["web.example", "WEB.example", "web.example.", "192.0.2.7", "2001:db8::7"] {
            #expect(isTrusted(der, host), "\(host)")
        }
        for host in ["", ".", " ", "example", "a.web.example", "web.example.invalid", "192.0.2.8", "2001:db8::8", "web.example\0.invalid"] {
            #expect(!isTrusted(der, host), "\(host)")
        }
        // The same certificate, but this Mac doesn't know the authority.
        #expect(!CertificateCheck.isTrustedBySystem(der: der, host: "web.example"))
    }

    @Test func aNameOnlyInTheSubjectIsNotEnough() throws {
        #expect(!isTrusted(try authority.issue(""), "web.example"))
        #expect(!isTrusted(try authority.issue("DNS:192.0.2.7"), "192.0.2.8"))
    }

    @Test func datesCount() throws {
        #expect(!isTrusted(try authority.issue("DNS:web.example", from: "240101000000Z", to: "240601000000Z"), "web.example"))
        #expect(!isTrusted(try authority.issue("DNS:web.example", from: "480101000000Z", to: "480601000000Z"), "web.example"))
    }

    @Test func selfSignedAndUnreadableAreNotTrusted() throws {
        let der = try authority.selfSigned("DNS:web.example")
        #expect(!CertificateCheck.isTrustedBySystem(der: der, host: "web.example"))
        #expect(!isTrusted(der, "web.example"))
        for bad in [Data(), Data("garbage".utf8), der.prefix(100)] {
            #expect(!CertificateCheck.isTrustedBySystem(der: bad, host: "web.example"))
        }
    }

    @Test func unknownApprovedChanged() throws {
        let (a, b) = (try authority.issue("DNS:web.example"), try authority.issue("DNS:web.example"))
        guard case .ask(let shown, let reasons) = judge(a, flags: 1) else { Issue.record("should ask"); return }
        #expect(reasons == [.hostMismatch, .notTrustedBySystem])
        #expect(shown.subject == "CN=web.example" && shown.issuer == "CN=Fairlead Test CA" && shown.names == ["web.example"])

        #expect(judge(a, system: true) == .accept)
        #expect(try open().get().lookup(host: "web.example", port: 3389) == nil, "nothing is approved automatically")
        for flag: UInt32 in [1, 2, 4, 8, 16] {
            guard case .ask = judge(a, flags: flag, system: true) else { Issue.record("flag \(flag) should ask"); return }
        }

        try open().get().trust(host: "web.example", port: 3389, certificate: shown)
        #expect(judge(a, host: "WEB.example.") == .accept)
        // A renewal from an authority macOS trusts is still a change.
        for system in [false, true] {
            guard case .changed(let new, let approved) = judge(b, system: system) else { Issue.record("should be refused"); return }
            #expect(new.sha256 != shown.sha256 && approved.sha256 == shown.sha256)
        }
        for (host, port) in [("web.example", UInt16(3390)), ("other.example", 3389)] {
            guard case .ask = judge(a, host: host, port: port) else { Issue.record("\(host):\(port) should ask"); return }
        }
    }

    @Test func whatCannotBeCheckedIsRefused() throws {
        let der = try authority.issue("DNS:web.example")
        let refused = { (answer: CertificateAnswer) in if case .refuse(let message) = answer { !message.isEmpty } else { false } }
        for bad in [Data(), Data("garbage".utf8), der.dropLast(), der + [0], der + Data(count: 1_000_000)] {
            #expect(refused(judge(bad, system: true)))
        }
        for host in ["", ".", "-x", "a b"] { #expect(refused(judge(der, host: host, system: true))) }
        #expect(refused(judge(der, port: 0, system: true)))

        for text in ["", "{", #"{"format": 2, "certificates": []}"#] {
            try Data(text.utf8).write(to: list)
            #expect(refused(judge(der, system: true)), "\(text)")
        }
    }

    @Test func theRealCheckUsesTheSystem() throws {
        let der = try authority.issue("DNS:web.example")
        let answer = CertificateCheck.judge(der: der, host: "web.example", port: 3389, flags: 0, store: open())
        guard case .ask(_, let reasons) = answer else { Issue.record("should ask"); return }
        #expect(reasons == [.notTrustedBySystem])
    }
}
