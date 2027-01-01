import Foundation
import Synchronization
import Testing
@testable import FairleadKit

// The kinds of connections that Fairlead makes itself, against Tests/FakeServers.

private let fakeServers = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "FakeServers").path

@MainActor private func eventually(_ seconds: Double = 8, _ done: () -> Bool) async -> Bool {
    let deadline = Date.now + seconds
    while !done() {
        if .now > deadline { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}

/// A server that prints its port first and then what it notices. Stopped when released.
private final class FakeServer: Sendable {
    let process = Process(), port: UInt16
    private let input = Pipe(), lines = Mutex<[String]>([])
    var log: [String] { lines.withLock { $0 } }

    init(_ script: String, _ arguments: String...) throws {
        process.executableURL = URL(filePath: "/usr/bin/python3")
        process.arguments = ["-I", fakeServers + "/" + script] + arguments
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        var first = Data()
        while let byte = try output.fileHandleForReading.read(upToCount: 1), byte != Data("\n".utf8) { first += byte }
        port = try #require(UInt16(String(decoding: first, as: UTF8.self)))
        let rest = Mutex(Data())
        output.fileHandleForReading.readabilityHandler = { [weak self] file in
            let data = file.availableData
            guard !data.isEmpty else { return file.readabilityHandler = nil }
            let new = rest.withLock { buffer in
                buffer += data
                var parts = buffer.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
                buffer = Data(parts.removeLast())
                return parts.map { String(decoding: $0, as: UTF8.self) }
            }
            self?.lines.withLock { $0 += new }
        }
    }

    func tell(_ command: String) throws { try input.fileHandleForWriting.write(contentsOf: Data((command + "\n").utf8)) }
    deinit { process.terminate() }
}

@MainActor @Suite struct TelnetTests {
    @MainActor private final class Terminal {
        var text = "", asked: [TelnetPrompt] = [], problem: String??
        var link: TelnetLink?
        init(_ port: UInt16, socket: String? = nil) {
            link = TelnetLink(to: Endpoint(host: "127.0.0.1", port: port, socket: socket, timeoutSeconds: 5), columns: 90, rows: 30) { [weak self] in
                switch $0 {
                case .connected: break
                case .received(let data): self?.text += String(decoding: data, as: UTF8.self)
                case .asked(let prompt): self?.asked.append(prompt)
                case .closed(let problem): self?.problem = .some(problem)
                }
            }
        }
    }

    @Test func signsInTypesAndEnds() async throws {
        let server = try FakeServer("telnet.py", "Fake-Passw0rd"), terminal = Terminal(server.port)
        #expect(await eventually { terminal.asked == [.username] })
        terminal.link?.answer("tester")
        #expect(await eventually { terminal.asked == [.username, .password] })
        terminal.link?.answer("Fake-Passw0rd")
        #expect(await eventually { terminal.text.contains("WELCOME") })
        #expect(!terminal.text.contains("Fake-Passw0rd"))
        #expect(server.log.contains("size 90 30") && server.log.contains("terminal XTERM-256COLOR"))
        terminal.link?.resize(columns: 100, rows: 40)
        #expect(await eventually { server.log.contains("size 100 40") })
        #expect(terminal.link?.typed(Data("exit\r".utf8)) == Data(), "the server echoes")
        #expect(await eventually { terminal.problem != nil })
        #expect(terminal.problem == .some(nil), "a proper end")
    }

    @Test func aDroppedConnectionIsAProblem() async throws {
        let server = try FakeServer("telnet.py", "Fake-Passw0rd"), terminal = Terminal(server.port)
        #expect(await eventually { terminal.asked == [.username] })
        try server.tell("drop")
        #expect(await eventually { terminal.problem != nil })
        #expect(terminal.problem??.contains("closed the connection") == true)
    }

    @Test func releasingItEndsTheConnection() async throws {
        let server = try FakeServer("telnet.py", "Fake-Passw0rd")
        var terminal: Terminal? = Terminal(server.port)
        #expect(await eventually { terminal?.text.contains("login:") == true })
        terminal?.link?.close()
        terminal = nil
        #expect(await eventually { server.log.contains("gone") })
    }
}

@Suite struct TunnelProxyTests {
    @Test(arguments: ["localhost", "LOCALHOST.", "a.localhost", "127.0.0.1", "127.1", "2130706433", "0x7f.1", "0.0.0.0", "::1", "::", "::ffff:127.0.0.1"])
    func thisMacInAnySpelling(_ host: String) { #expect(TunnelProxy.isThisMac(host)) }

    /// WebKit goes straight to these, whatever proxy it has.
    @Test func thisMacInItsNetwork() {
        for address in TunnelProxy.ownAddresses() where address.count == 4 {
            let text = address.map(String.init).joined(separator: ".")
            #expect(TunnelProxy.isThisMac(text) && TunnelProxy.isThisMac("::ffff:" + text))
        }
        #expect(TunnelProxy.ownAddresses().contains(Data([127, 0, 0, 1])))
    }

    @Test(arguments: ["192.0.2.1", "web.example", "localhost.example", "2001:db8::1", "128.0.0.1", "::ffff:192.0.2.1", "1270.example"])
    func otherServers(_ host: String) { #expect(!TunnelProxy.isThisMac(host)) }

    @Test func rulesAreValidAndNameOneServer() throws {
        for (host, port) in [("web.example", UInt16(443)), ("2001:db8::1", 8443), ("192.0.2.1", 80)] {
            let text = TunnelProxy.rules(host: host, port: port)
            let list = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: [String: String]]])
            #expect(list.first?["action"]?["type"] == "block")
            let allowed = try list.dropFirst().map { try Regex(#require($0["trigger"]?["url-filter"])) }
            func passes(_ url: String) -> Bool { allowed.contains { url.firstMatch(of: $0) != nil } }
            let name = host.contains(":") ? "[\(host)]" : host
            #expect(passes("https://\(name):\(port)/a") && passes("wss://\(name):\(port)/a"))
            #expect(passes("https://\(name)/") == (port == 443) && passes("http://\(name)/") == (port == 80))
            for other in ["https://\(name):1/", "https://\(name).evil.example:\(port)/", "http://127.0.0.1:\(port)/", "https://evil.example/https://\(name):\(port)/",
                          "https://webxexample:443/", "https://a@\(name).evil.example/"] { #expect(!passes(other), "\(other)") }
        }
    }

    /// Talks to the proxy as another program on this Mac could.
    private func ask(_ port: UInt16, _ text: String) async throws -> String {
        try await Task.detached {
            let process = Process(), input = Pipe(), output = Pipe()
            process.executableURL = URL(filePath: "/usr/bin/nc")
            process.arguments = ["-w", "2", "127.0.0.1", String(port)]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: Data(text.utf8))
            let answer = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: answer, as: UTF8.self)
        }.value
    }

    @Test func strangersGetNothing() async throws {
        let proxy = try await TunnelProxy(to: "web.example", port: 443, through: "/nonexistent/fairlead")
        async let nobody = ask(proxy.port, "CONNECT web.example:443 HTTP/1.1\r\n\r\n")
        async let guess = ask(proxy.port, "CONNECT web.example:443 HTTP/1.1\r\nProxy-Authorization: Basic ZmFpcmxlYWQ6ZmFrZQ==\r\n\r\n")
        async let plain = ask(proxy.port, "GET http://web.example/ HTTP/1.1\r\n\r\n")
        for answer in try await [nobody, guess, plain] { #expect(answer.hasPrefix("HTTP/1.1 407 "), "\(answer)") }
        #expect(!proxy.wasUsed)
    }
}

@Suite struct WebAddressTests {
    @Test func aWholeAddressCanBePasted() {
        let item = Item(new: .http, host: "https://web.example:8443/admin").completed()
        #expect((item.kind, item.host, item.port, item.own[.webPath], item.name) == (.https, "web.example", 8443, "/admin", "web.example"))
        #expect(Item(new: .http, host: "https://web.example").completed().port == 443)
        #expect(Item(new: .https, name: "Portal", host: "web.example").completed().host == "web.example")
        #expect(Item(new: .ssh, host: "https://web.example").completed().host == "https://web.example", "refused later")
    }

    @Test func namesInCertificates() {
        #expect(CertificateCheck.covers("Web.Example", "web.example."))
        #expect(CertificateCheck.covers("*.web.example", "a.web.example"))
        #expect(!CertificateCheck.covers("*.web.example", "a.b.web.example"))
        #expect(!CertificateCheck.covers("*.web.example", "web.example"))
        #expect(!CertificateCheck.covers("*.0.2.1", "192.0.2.2"))
    }
}

@Suite struct KeysymTests {
    @Test func keysAndCharacters() {
        #expect(Keysym.forKey(0x24, characters: "\r") == 0xFF0D)
        #expect(Keysym.forKey(0x7B, characters: "\u{F702}") == 0xFF51)
        #expect(Keysym.forKey(0x00, characters: "A") == 0x41)
        #expect(Keysym.forKey(0x00, characters: "é") == 0xE9)
        #expect(Keysym.forKey(0x00, characters: "€") == 0x0100_20AC)
        for nothing in ["", "\u{F704}", "\u{1}", "\u{7F}"] { #expect(Keysym.forKey(0x00, characters: nothing) == nil) }
    }
}
