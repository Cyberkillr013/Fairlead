import SwiftUI
import FairleadKit

/// One Telnet tab. Types the username by itself, but sends a saved password only after
/// a click, because everyone on the way can read it.
@MainActor @Observable
final class TelnetSession: NetSession {
    private let host = TerminalHost()
    /// The server asks for a password and there is a saved one.
    private(set) var offersPassword = false
    private let savedPassword: () throws -> String?
    private var link: TelnetLink?
    /// The user agreed to send the saved password, for as long as the tab is open.
    private var maySendPassword = false

    override var terminal: TerminalHost? { host }

    init(_ place: Place, guide: TunnelGuide?, savedPassword: @escaping () throws -> String?) {
        self.savedPassword = savedPassword
        super.init(place, guide: guide)
        host.remote = (typed: { [weak self] in self?.typed($0) }, resized: { [weak self] in self?.link?.resize(columns: $0, rows: $1) })
    }

    override func open(_ endpoint: Endpoint) {
        drop()
        let size = host.size
        link = TelnetLink(to: endpoint, columns: size.ws_col, rows: size.ws_row) { [weak self] in self?.handle($0) }
    }

    override func drop() {
        link?.close()
        link = nil
        offersPassword = false
    }

    override func forgetSecrets() { maySendPassword = false }
    override func picture() -> NSImage? { host.snapshot() }
    override func focusIfFree() { host.focusIfFree() }

    private func handle(_ event: TelnetLink.Event) {
        switch event {
        case .connected: opened()
        case .received(let data): host.show(Array(data)[...])
        case .asked(.username): if !place.username.isEmpty { link?.answer(place.username) }
        case .asked(.password):
            guard ((try? savedPassword()) ?? nil) != nil else { return }
            if maySendPassword { sendPassword() } else { offersPassword = true }
        case .closed(nil): finish("Session ended", "")
        case .closed(let problem?): lost(problem)
        }
    }

    private func typed(_ keys: ArraySlice<UInt8>) {
        guard let link else { return }
        offersPassword = false
        let echo = link.typed(Data(keys))
        if !echo.isEmpty { host.show(Array(echo)[...]) }
    }

    /// The user has seen that it isn't encrypted and wants it sent.
    func sendPassword() {
        offersPassword = false
        guard let link, let password = (try? savedPassword()) ?? nil else { return }
        maySendPassword = true
        link.answer(password)
        host.focus()
    }

    func declinePassword() {
        offersPassword = false
        host.focus()
    }
}

struct TelnetView: View {
    let session: TelnetSession
    @Environment(\.colorScheme) private var windowScheme
    private var palette: TerminalPalette { Style.shared.terminal }

    var body: some View {
        if let terminal = session.terminal {
            TerminalContainer(host: terminal).padding([.leading, .top], 10)
                .background(Color(palette.background))
                .overlay {
                    if session.offersPassword {
                        PlainPasswordPrompt(place: session.place, protocolName: session.place.kind.title, hop: session.guide?.server.name,
                                            onSend: { session.sendPassword() }, onDecline: { session.declinePassword() })
                            .environment(\.colorScheme, windowScheme)
                    }
                }
        }
    }
}

/// Asks before a saved password is sent where others can read it.
struct PlainPasswordPrompt: View {
    let place: NetSession.Place
    /// What doesn't encrypt it.
    let protocolName: String
    /// The last SSH server on the way, up to which everything is encrypted.
    let hop: String?
    let onSend: () -> Void, onDecline: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            TrustHeading(symbol: "lock.open.fill", color: .caution, title: "Send the saved password without encryption?",
                         text: "\(place.name) asks for a password. \(protocolName) doesn't encrypt it, so anyone on the network between \(hop ?? "this Mac") and \(place.host) can read it.")
            HStack {
                Button("Send Password", action: onSend)
                Spacer()
                Button("Don't Send", action: onDecline).buttonStyle(.borderedProminent).tint(.trustFill).keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        }
        .modifier(Card())
    }
}
