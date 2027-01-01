import SwiftUI
import FairleadKit

/// The inside of an SSH tab.
struct SSHSessionView: View {
    let session: SSHSession
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var windowScheme
    private var palette: TerminalPalette { Style.shared.terminal }

    var body: some View {
        VStack(spacing: 0) {
            TerminalContainer(host: session.terminal).id(session.id)
                .padding([.leading, .top], 10)
                .overlay { overlay }
            statusBar
        }
        .background(Color(palette.background))
        .environment(\.colorScheme, palette.isDark ? .dark : .light)
    }

    @ViewBuilder private var overlay: some View {
        if let question = session.question {
            PasswordPrompt(session: session, question: question).id(question.id).environment(\.colorScheme, windowScheme)
        } else if let plan = session.plan {
            LostConnection(picture: session.lastPicture, title: "Disconnected", reason: plan.reason, plan: plan,
                           onReconnect: { session.tryAgain() }, onStop: { session.giveUp() })
        } else if case .ended(let title, let detail) = session.phase, let picture = session.lastPicture {
            LostConnection(picture: picture, title: title, reason: detail,
                           onReconnect: { model.reconnect(session.id) }, onStop: { model.closeSession(session.id) })
        } else if session.phase == .connecting {
            ProgressView("Connecting to \(session.server.target.host)…").controlSize(.large).tint(Color(palette.foreground)).foregroundStyle(Color(palette.foreground))
        }
    }

    private var statusBar: some View {
        HStack(spacing: 7) {
            Image(systemName: status.symbol)
            Text(status.text).lineLimit(1).truncationMode(.tail)
            Spacer()
            if case .ended = session.phase {
                Button("Reconnect") { model.reconnect(session.id) }
                Button("Close") { model.closeSession(session.id) }
            } else if let key = session.key, session.phase == .connected {
                Text(key.algorithm.replacing("ssh-", with: "").uppercased()).foregroundStyle(Color(white: palette.isDark ? 0.7 : 0.35)).help(key.fingerprint)
            }
        }
        .font(.app(.caption)).foregroundStyle(status.color).controlSize(.small)
        .padding(.horizontal, 16).frame(height: 34)
    }

    private var status: (symbol: String, text: String, color: Color) {
        // On the terminal's own background, whatever the palette.
        func shade(_ dark: UInt32, _ light: UInt32) -> Color { Color(RGB(palette.isDark ? dark : light).readable(on: palette.background)) }
        let calm = shade(0xBFBFBF, 0x595959), good = shade(0x8FDBB0, 0x146B3D), warn = shade(0xFFD18A, 0x8A4700)
        return switch session.phase {
        case .connecting where session.plan != nil: ("arrow.clockwise", "Disconnected, trying again", warn)
        case .connecting: ("ellipsis.circle", "Connecting", calm)
        case .connected where session.trustedOnce: ("lock.open", "Connected, host key trusted for this session only", warn)
        case .connected: ("lock.fill", "Connected, host key trusted", good)
        case .unknownKey: ("questionmark.circle", "Waiting for you to check the host key", warn)
        case .changedKey: ("xmark.shield.fill", "Blocked: the host key has changed", warn)
        case .ended(let title, let detail): ("bolt.slash", detail.isEmpty ? title : "\(title). \(detail)", calm)
        }
    }
}

struct PasswordPrompt: View {
    let session: any HostKeyAsker, question: SSHSession.Question
    @ViewState private var text = ""
    @ViewState private var save = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(question.question.isAccountPassword ? "Password for \(session.server.target.display)" : "\(session.server.target.host) asks")
                .font(.headline)
            if let end = session.server.onTheWayTo {
                Text("\(session.server.name) is on the way to \(end).").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !question.question.isAccountPassword {
                // The server or ssh wrote this, so it is shown as a quote.
                // ssh knows the server by our own fixed name; show the real one.
                Text(question.question.text.replacing(hostKeyAlias(), with: session.server.target.host)).font(.callout.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            Group {
                if question.question.isSecret {
                    SecureField(question.question.isAccountPassword ? "Password" : "Answer", text: $text)
                } else {
                    TextField("Answer", text: $text)
                }
            }
            .textFieldStyle(.roundedBorder).controlSize(.large).focused($focused).onSubmit(send)
            if question.canSave { Toggle("Save in Keychain", isOn: $save) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { session.cancelQuestion() }.keyboardShortcut(.cancelAction)
                Button("Continue", action: send).buttonStyle(.borderedProminent).tint(.trustFill).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 380)
        .background(Color(nsColor: .windowBackgroundColor), in: .rect(cornerRadius: 18))
        .shadow(radius: 30, y: 10).tint(.trustAccent).systemFont()
        .onAppear { focused = true }
    }

    private func send() {
        let answer = text
        text = ""
        session.reply(answer, save: save)
    }
}

/// Asks about an unknown host key, or explains why a changed one is blocked.
struct HostKeyDialog: View {
    let session: any HostKeyAsker
    @Environment(AppModel.self) private var model
    @ViewState private var copied = false

    var body: some View {
        Group {
            switch session.keyState {
            case .unknown(let key): unknown(key)
            case .changed(let trusted, let presented): changed(trusted, presented)
            case nil: Color.clear.frame(width: 1, height: 1)
            }
        }
        .padding(24).tint(.trustAccent)
        // Only the session's own state closes this, so it can't close another one's question.
        .interactiveDismissDisabled().onExitCommand { session.dismissBlocked() }
    }

    /// Says so if this isn't the server the user asked for, but one on the way to it.
    private var route: String {
        session.server.onTheWayTo.map { "You connect to \($0) through this server. " } ?? ""
    }

    private func unknown(_ key: HostKey) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            TrustHeading(symbol: "questionmark", color: .caution, title: "Fairlead doesn't know this server's host key",
                         text: "\(session.server.name): \(session.server.target.host), port \(String(session.server.target.port)). \(route)This is the first time you connect to it.")
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("\(key.algorithm) fingerprint").fontWeight(.semibold)
                    Spacer()
                    Button(copied ? "Copied" : "Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(key.fingerprint, forType: .string)
                        copied = true
                    }
                    .controlSize(.small)
                }
                fingerprint(key)
            }
            .padding(14).background(.primary.opacity(0.06), in: .rect(cornerRadius: 12))
            Text("Compare the fingerprint with one you got from the server itself, for example with ssh-keygen -lf on its host key file. If you can't, don't connect. Your username and password have not been sent.")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Trust and Connect") { session.trust(key, remember: true) }
                Button("Connect Once") { session.trust(key, remember: false) }
                Spacer()
                Button("Don't Connect") { session.dismissBlocked() }.buttonStyle(.borderedProminent).tint(.trustFill).keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        }
        .frame(width: 540)
    }

    private func changed(_ trusted: HostKey, _ presented: HostKey) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            TrustHeading(symbol: "xmark", color: .red, title: "Blocked: the host key of \(session.server.name) has changed",
                         text: "\(route)\(session.server.target.host) shows a different host key from the one you trusted. Someone may be intercepting the connection. Fairlead did not connect and did not send your password.")
            // Above each other, so the fingerprints line up for comparing.
            VStack(spacing: 8) {
                box(trusted.sinceMs.map { "Trusted since \(Date(timeIntervalSince1970: Double($0) / 1000).formatted(date: .long, time: .omitted))" } ?? "Trusted for this session", trusted)
                    .background(.primary.opacity(0.06), in: .rect(cornerRadius: 12))
                box("Shown just now", presented).background(.red.opacity(0.14), in: .rect(cornerRadius: 12))
            }
            Text("If you rebuilt this server or replaced its key, check the new fingerprint on the server first. Then use Forget in the properties panel, and Fairlead will ask you again the next time you connect. You can't continue from here.")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Show in Properties") { model.reveal(session.server.id); session.dismissBlocked() }.disabled(model.library[session.server.id] == nil)
                Spacer()
                Button("Close") { session.dismissBlocked() }.buttonStyle(.borderedProminent).tint(.trustFill).keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        }
        .frame(width: 560)
    }

    private func box(_ title: String, _ key: HostKey) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).fontWeight(.semibold)
            Text(key.algorithm).font(.callout).foregroundStyle(.secondary)
            fingerprint(key)
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func fingerprint(_ key: HostKey) -> some View {
        // One line only: wrapping would add a hyphen that isn't part of the fingerprint.
        Text(key.fingerprint).font(.body.monospaced()).lineLimit(1).minimumScaleFactor(0.6).textSelection(.enabled)
    }
}

/// The picture, title and explanation at the top of a trust question.
struct TrustHeading: View {
    let symbol: String, color: Color, title: String, text: String

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol).font(.system(size: 20, weight: .bold)).foregroundStyle(color)
                .frame(width: 44, height: 44).background(color.opacity(0.16), in: .rect(cornerRadius: 12)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title3.bold())
                Text(text).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Forgetting a server's key turns "blocked" back into "ask", so it takes some typing.
struct ForgetKeyDialog: View {
    let item: Item
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @ViewState private var typed = ""
    @ViewState private var problem = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Forget the \(item.kind.usesCertificate ? "certificate" : "host key") of \(item.name)?").font(.title3.bold())
            Text("Fairlead will treat this server as unknown and ask you to check its fingerprint next time. Do this only if you know why it changed.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Type \(item.name) to confirm", text: $typed).textFieldStyle(.roundedBorder).controlSize(.large)
            if !problem.isEmpty { Text(problem).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Forget", role: .destructive) {
                    do { try model.forgetIdentity(of: item); dismiss() } catch { problem = userMessage(error) }
                }
                .disabled(typed != item.name)
            }
            .controlSize(.large)
        }
        .padding(24).frame(width: 440)
    }
}
