import SwiftUI
import FairleadKit

/// What the host key dialog is about.
enum HostKeyState: Equatable { case unknown(HostKey), changed(trusted: HostKey, presented: HostKey) }

/// Something that can ask the user about SSH servers: an SSH tab, or the way to a remote desktop.
@MainActor
protocol HostKeyAsker: AnyObject {
    /// The server the question is about.
    var server: SSHSession.Server { get }
    var keyState: HostKeyState? { get }
    var question: SSHSession.Question? { get }
    func trust(_ presented: HostKey, remember: Bool)
    func dismissBlocked()
    func reply(_ text: String, save: Bool)
    func cancelQuestion()
}

struct HostKeyRequest: Identifiable {
    let id: String, asker: any HostKeyAsker
}

extension SSHSession: HostKeyAsker {
    var keyState: HostKeyState? {
        switch phase {
        case .unknownKey(let key): .unknown(key)
        case .changedKey(let trusted, let presented): .changed(trusted: trusted, presented: presented)
        default: nil
        }
    }
}

/// Opens the SSH connections that lead to a server, and asks the user what they ask.
@MainActor @Observable
final class TunnelGuide: HostKeyAsker {
    private(set) var server: SSHSession.Server
    private(set) var keyState: HostKeyState?
    private(set) var question: SSHSession.Question?
    /// The socket that leads to the server, or why there is none.
    @ObservationIgnored var onOpen: (String) -> Void = { _ in }
    /// The same for a tunnel that leads to a server's files.
    @ObservationIgnored var onFiles: (ByteChannel) -> Void = { _ in }
    @ObservationIgnored var onEnd: (_ title: String, _ detail: String, _ canRetry: Bool) -> Void = { _, _, _ in }
    private let tunnel: SSHTunnel, destination: String

    init(_ tunnel: SSHTunnel, to destination: String) {
        self.tunnel = tunnel; self.destination = destination
        server = Self.server(tunnel, destination)
        tunnel.onChange = { [weak self] in self?.changed() }
    }

    private static func server(_ tunnel: SSHTunnel, _ destination: String) -> SSHSession.Server {
        .init(id: tunnel.hop.id, name: tunnel.hop.name, target: tunnel.hop.target, onTheWayTo: tunnel.isAtDestination ? nil : destination)
    }

    var trustedOnce: Bool { tunnel.trustedOnce }
    var sentPassword: Bool { tunnel.sentPassword }
    /// Why the last server on the way couldn't reach the destination.
    var unreachable: String? { tunnel.unreachable }
    /// The user has to decide or type something.
    @ObservationIgnored var onAsk: () -> Void = {}
    func open(again: Bool = false) { tunnel.open(again: again) }
    func close() { tunnel.close() }

    private func changed() {
        server = Self.server(tunnel, destination)
        question = nil
        keyState = nil
        switch tunnel.state {
        case .closed, .opening, .open(.port): break
        case .unknownKey(let key):
            keyState = .unknown(key)
            onAsk()
        case .changedKey(let trusted, let presented):
            keyState = .changed(trusted: trusted, presented: presented)
            onAsk()
        case .question(let asked, let canSave):
            onAsk()
            question = .init(question: asked, canSave: canSave) { [tunnel] text, save in
                if let text { tunnel.reply(text, save: save) } else { tunnel.close() }
            }
        case .open(.socket(let path)): onOpen(path)
        case .open(.files(let channel)): onFiles(channel)
        case .failed(let title, let detail):
            // Trying a refused password again and again could lock the account.
            onEnd(title, detail, !detail.contains("Permission denied") && !detail.contains("authentication failures"))
        }
    }

    func trust(_ presented: HostKey, remember: Bool) { tunnel.trust(presented, remember: remember) }

    func dismissBlocked() {
        let blocked = if case .changed = keyState { true } else { false }
        keyState = nil
        tunnel.close()
        onEnd(blocked ? "Blocked" : "Not connected", blocked ? "The host key of \(server.name) has changed." : "You didn't trust the host key of \(server.name).", false)
    }

    func reply(_ text: String, save: Bool) {
        guard let current = question else { return }
        question = nil
        current.answer(text, save && current.canSave)
    }

    func cancelQuestion() {
        question = nil
        tunnel.close()
        onEnd("Not connected", "You cancelled signing in to \(server.name).", false)
    }
}
