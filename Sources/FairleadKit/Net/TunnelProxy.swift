import Foundation
import Network
import Synchronization

/// Leads WebKit through an SSH tunnel to one server.
///
/// WebKit can only use a proxy on a port, and every program on this Mac can connect to
/// a port. So this one wants a password that exists only in memory.
///
/// WebKit also ignores proxies for this Mac's own addresses: 127.0.0.1, but also the one
/// it has in its network, which a server in another network may have as well. Behind a
/// tunnel those mean another computer, so the browser gets `browserHost` instead, and
/// `rules` keep the page from loading anything that isn't on that server.
public final class TunnelProxy: Sendable {
    /// For the browser's data store.
    public let configuration: ProxyConfiguration
    /// What to use as the host in addresses.
    public let browserHost: String
    private let listener: NWListener
    private final class Flag: Sendable { let isSet = Atomic(false) }
    private let used = Flag()
    /// Whether the browser came through here at all.
    public var wasUsed: Bool { used.isSet.load(ordering: .relaxed) }

    /// A source for WebKit's content rules: everything is blocked but this server.
    public var rules: String { Self.rules(host: browserHost, port: destination) }
    private let destination: UInt16

    /// - Parameters:
    ///   - host: the only server it leads to, with its port.
    ///   - socket: the exit of the tunnel.
    public init(to host: String, port: UInt16, through socket: String) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let password = UUID().uuidString + UUID().uuidString, queue = DispatchQueue(label: "fairlead.proxy")
        browserHost = Self.isThisMac(host) ? Self.standIn : host
        destination = port
        let name = browserHost.contains(":") ? "[\(browserHost)]" : browserHost
        let expected = (line: "CONNECT \(name):\(port) HTTP/1.1".lowercased(),
                        login: "basic " + Data("fairlead:\(password)".utf8).base64EncodedString())
        let used = used
        listener.newConnectionHandler = { Visitor($0, expected: expected, socket: socket, queue: queue) { used.isSet.store(true, ordering: .relaxed) }.start() }
        let ready: UInt16 = try await withCheckedThrowingContinuation { done in
            let waiting = Mutex<CheckedContinuation<UInt16, any Error>?>(done)
            listener.stateUpdateHandler = { state in
                let result: Result<UInt16, any Error>
                switch state {
                case .ready: result = .success(listener.port?.rawValue ?? 0)
                case .failed(let error): result = .failure(error)
                case .cancelled: result = .failure(CancellationError())
                default: return
                }
                waiting.withLock { $0?.resume(with: result); $0 = nil }
            }
            listener.start(queue: queue)
        }
        self.listener = listener
        guard let port = NWEndpoint.Port(rawValue: ready) else { throw POSIXError(.EADDRNOTAVAIL) }
        var configuration = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: port))
        configuration.applyCredential(username: "fairlead", password: password)
        configuration.allowFailover = false
        self.configuration = configuration
    }

    /// ".internal" is reserved for private use, so no real server has this name.
    static let standIn = "localhost.internal"

    /// Whether macOS would take this for the Mac itself, in any spelling.
    static func isThisMac(_ host: String) -> Bool {
        var host = host.lowercased()
        while host.last == "." { host.removeLast() }
        if host == "localhost" || host.hasSuffix(".localhost") { return true }
        var name = [CChar](repeating: 0, count: 256)
        if gethostname(&name, name.count - 1) == 0 {
            let own = String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self).lowercased()
            if host == own || host + ".local" == own || host == own + ".local" { return true }
        }
        var v4 = in_addr(), v6 = in6_addr()
        if inet_aton(host, &v4) != 0 { return [0, 127].contains(UInt32(bigEndian: v4.s_addr) >> 24) || ownAddresses().contains(withUnsafeBytes(of: v4) { Data($0) }) }
        guard inet_pton(AF_INET6, host, &v6) == 1 else { return false }
        let bytes = withUnsafeBytes(of: v6) { Array($0) }
        if ownAddresses().contains(Data(bytes)) { return true }
        // ::, ::1 and IPv4 addresses written as IPv6.
        if bytes.prefix(15).allSatisfy({ $0 == 0 }) { return bytes[15] <= 1 }
        return bytes.prefix(10).allSatisfy { $0 == 0 } && [bytes[10], bytes[11]] == [0xFF, 0xFF] && ([0, 127].contains(bytes[12]) || ownAddresses().contains(Data(bytes[12...])))
    }

    /// Of all network interfaces, 4 or 16 bytes each.
    static func ownAddresses() -> Set<Data> {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var found: Set<Data> = [], next = first
        while let at = next {
            if let address = at.pointee.ifa_addr {
                switch Int32(address.pointee.sa_family) {
                case AF_INET: address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { _ = found.insert(withUnsafeBytes(of: $0.pointee.sin_addr) { Data($0) }) }
                case AF_INET6: address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { _ = found.insert(withUnsafeBytes(of: $0.pointee.sin6_addr) { Data($0) }) }
                default: break
                }
            }
            next = at.pointee.ifa_next
        }
        return found
    }

    static func rules(host: String, port: UInt16) -> String {
        // Checked by the core, so only dots and brackets have a meaning in a pattern.
        let name = (host.contains(":") ? "[\(host)]" : host).lowercased().map { ".[]".contains($0) ? "\\\\\($0)" : String($0) }.joined()
        // Browsers leave out the usual port. (These patterns have no "or".)
        let short = port == 443 ? ["https", "wss"] : port == 80 ? ["http", "ws"] : []
        let patterns = ["^[a-z]+://\(name):\(port)/"] + short.map { "^\($0)://\(name)/" }
        let allowed = (patterns + ["^about:", "^blob:", "^data:"]).map { #"{"trigger": {"url-filter": "\#($0)"}, "action": {"type": "ignore-previous-rules"}}"# }
        return "[" + ([#"{"trigger": {"url-filter": ".*"}, "action": {"type": "block"}}"#] + allowed).joined(separator: ", ") + "]"
    }

    public func stop() { listener.cancel() }
    deinit { listener.cancel() }

    var port: UInt16 { listener.port?.rawValue ?? 0 }

    /// One connection from the browser. Everything happens on the proxy's queue.
    private final class Visitor: @unchecked Sendable {
        private let browser: NWConnection, server: NWConnection, expected: (line: String, login: String), queue: DispatchQueue
        private let onUse: @Sendable () -> Void
        private var head = Data()

        init(_ browser: NWConnection, expected: (line: String, login: String), socket: String, queue: DispatchQueue, onUse: @escaping @Sendable () -> Void) {
            self.onUse = onUse
            self.browser = browser; self.expected = expected; self.queue = queue
            server = NWConnection(to: .unix(path: socket), using: .tcp)
        }

        func start() {
            browser.start(queue: queue)
            readHead()
        }

        private func end() { browser.cancel(); server.cancel() }

        private func readHead() {
            browser.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [self] data, _, isDone, error in
                head += data ?? Data()
                guard let end = head.range(of: Data("\r\n\r\n".utf8)) else {
                    if isDone || error != nil || head.count > 16_384 { self.end() } else { readHead() }
                    return
                }
                let lines = String(decoding: head[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let rest = Data(head[end.upperBound...])
                head = Data()
                answer(lines, rest)
            }
        }

        private func answer(_ lines: [String], _ rest: Data) {
            let login = lines.dropFirst().first { $0.lowercased().hasPrefix("proxy-authorization:") }?.split(separator: ":", maxSplits: 1).last?
                .trimmingCharacters(in: .whitespaces)
            // The scheme can be written in any case, what follows it can't.
            guard let login, login.prefix(6).lowercased() + login.dropFirst(6) == expected.login else {
                return reply("407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"Fairlead\"\r\nContent-Length: 0") { [self] in readHead() }
            }
            guard lines.first?.lowercased() == expected.line else {
                return reply("403 Forbidden\r\nContent-Length: 0") { [self] in end() }
            }
            onUse()
            server.stateUpdateHandler = { [self] state in
                switch state {
                case .ready:
                    server.stateUpdateHandler = nil
                    reply("200 Connection established") { [self] in
                        if !rest.isEmpty { server.send(content: rest, completion: .contentProcessed { _ in }) }
                        pass(from: browser, to: server)
                        pass(from: server, to: browser)
                    }
                case .failed, .waiting: reply("502 Bad Gateway\r\nContent-Length: 0") { [self] in end() }
                default: break
                }
            }
            server.start(queue: queue)
        }

        private func reply(_ text: String, then next: @escaping @Sendable () -> Void) {
            browser.send(content: Data("HTTP/1.1 \(text)\r\n\r\n".utf8), completion: .contentProcessed { [self] in if $0 == nil { next() } else { end() } })
        }

        /// Reads on only once the other side has taken what came before.
        private func pass(from: NWConnection, to: NWConnection) {
            from.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isDone, error in
                guard error == nil else { return end() }
                to.send(content: data, contentContext: isDone ? .finalMessage : .defaultMessage, isComplete: isDone, completion: .contentProcessed { [self] problem in
                    if problem != nil { end() } else if !isDone { pass(from: from, to: to) }
                })
            }
        }
    }
}
