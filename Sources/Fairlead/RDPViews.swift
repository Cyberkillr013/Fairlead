import SwiftUI
import FairleadKit

/// The inside of a remote desktop tab.
struct RDPSessionView: View {
    let session: RDPSession
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            RDPContainer(screen: session.screen).id(session.id)
                .overlay { if session.isDropTarget { dropHint } }
                .overlay(alignment: .bottom) { FileSendingView(files: session.files) }
                .overlay { overlay }
            statusBar
        }
        .background(.black)
    }

    private var dropHint: some View {
        Label("Drop to copy to \(session.name)", systemImage: "arrow.down.doc.fill").font(.title3.bold()).foregroundStyle(.white)
            .padding(.horizontal, 22).padding(.vertical, 14).background(.black.opacity(0.7), in: .capsule)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).padding(.top, 24)
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentTeal, lineWidth: 3).padding(3) }
            .allowsHitTesting(false)
    }

    @ViewBuilder private var overlay: some View {
        if let guide = session.guide, let question = guide.question {
            dimmed { EmptyView() }.overlay { PasswordPrompt(session: guide, question: question).id(question.id) }
        } else { state }
    }

    @ViewBuilder private var state: some View {
        switch session.phase {
        case .needsPassword(let wrong): SignInPrompt(session: session, wrong: wrong).id(wrong)
        case .connecting, .unknownCertificate:
            dimmed { ProgressView("Connecting to \(session.options.host)…").controlSize(.large) }
        case .reconnecting(let plan):
            LostConnection(picture: session.lastPicture, title: "Disconnected", reason: plan.reason, plan: plan,
                           onReconnect: { session.tryAgain() }, onStop: { session.giveUp() })
        case .ended(let title, let detail):
            LostConnection(picture: session.lastPicture, title: title, reason: detail,
                           onReconnect: { model.reconnect(session.id) }, onStop: { model.closeSession(session.id) })
        case .connected, .changedCertificate: EmptyView()
        }
    }

    private func dimmed(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(spacing: 12, content: content).foregroundStyle(.white).environment(\.colorScheme, .dark)
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(.black.opacity(0.72))
    }

    private var statusBar: some View {
        HStack(spacing: 7) {
            Image(systemName: status.symbol)
            Text(status.text).lineLimit(1)
            Spacer()
            if session.phase == .connected {
                Button("Ctrl+Alt+Del") { session.screen.view.sendControlAltDelete() }
            }
        }
        .font(.app(.caption)).foregroundStyle(status.color).controlSize(.small)
        .padding(.horizontal, 16).frame(height: 30)
        .background(Color(red: 0.05, green: 0.08, blue: 0.10)).environment(\.colorScheme, .dark)
    }

    private var status: (symbol: String, text: String, color: Color) {
        let calm = Color(white: 0.75), good = Color(red: 0.56, green: 0.86, blue: 0.69), warn = Color(red: 1, green: 0.82, blue: 0.54)
        return switch session.phase {
        case .connected where session.hasException:
            ("exclamationmark.triangle.fill", "Connected with a security exception: " + [
                session.options.allowWithoutNLA ? "NLA isn't required" : nil, session.options.allowTLS10 ? "TLS 1.0 is allowed" : nil,
            ].compactMap(\.self).joined(separator: ", "), warn)
        case .connected where session.trustedOnce || session.guide?.trustedOnce == true: ("lock.open", "Connected, certificate trusted for this session only", warn)
        case .connected: ("lock.fill", "Connected, encrypted, certificate trusted", good)
        case .needsPassword: ("key", "Waiting for your password", calm)
        case .connecting: ("ellipsis.circle", "Connecting", calm)
        case .unknownCertificate: ("questionmark.circle", "Waiting for you to check the certificate", warn)
        case .changedCertificate: ("xmark.shield.fill", "Blocked: the certificate has changed", warn)
        case .reconnecting: ("arrow.clockwise", "Disconnected, trying again", warn)
        case .ended(let title, _): ("bolt.slash", title, calm)
        }
    }
}

struct SignInPrompt: View {
    let session: RDPSession, wrong: Bool
    @ViewState private var username: String
    @ViewState private var password = ""
    @ViewState private var save = false
    @FocusState private var focus: Field?
    private enum Field { case username, password }

    init(session: RDPSession, wrong: Bool) {
        self.session = session; self.wrong = wrong
        _username = ViewState(initialValue: session.options.username)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Sign in to \(session.options.host)").font(.headline)
            if wrong { Text("Signing in failed. Check the username and password.").foregroundStyle(.red) }
            TextField("Username", text: $username).focused($focus, equals: .username)
            SecureField("Password", text: $password).focused($focus, equals: .password).onSubmit(go)
            if session.canSave { Toggle("Save password in Keychain", isOn: $save) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { session.giveUp() }.keyboardShortcut(.cancelAction)
                Button("Connect", action: go).buttonStyle(.borderedProminent).tint(.trustFill).keyboardShortcut(.defaultAction).disabled(username.isEmpty || password.isEmpty)
            }
        }
        .textFieldStyle(.roundedBorder).controlSize(.large)
        .padding(20).frame(width: 380)
        .background(Color(nsColor: .windowBackgroundColor), in: .rect(cornerRadius: 18))
        .shadow(radius: 30, y: 10).tint(.trustAccent).systemFont()
        .onAppear { focus = username.isEmpty ? .username : .password }
    }

    private func go() {
        guard !username.isEmpty, !password.isEmpty else { return }
        let secret = password
        password = ""
        session.signIn(username: username, password: secret, save: save)
    }
}

/// What the certificate dialog is about.
enum CertificateState: Equatable { case unknown(CertificateDetails), changed(approved: CertificateDetails, presented: CertificateDetails) }

/// A session that can ask the user about its server's certificate.
@MainActor
protocol CertificateAsker: AnyObject {
    var id: String { get }
    var name: String { get }
    var certificatePlace: (host: String, port: UInt16) { get }
    var certificateState: CertificateState? { get }
    func trust(remember: Bool)
    func dismissCertificate()
}

struct CertificateRequest: Identifiable {
    let id: String, asker: any CertificateAsker
}

extension RDPSession: CertificateAsker {
    var certificatePlace: (host: String, port: UInt16) { (options.host, options.port) }
    var certificateState: CertificateState? {
        switch phase {
        case .unknownCertificate(let details): .unknown(details)
        case .changedCertificate(let approved, let presented): .changed(approved: approved, presented: presented)
        default: nil
        }
    }
}

/// Asks about an unknown certificate, or explains why a changed one is blocked.
struct CertificateDialog: View {
    let session: any CertificateAsker
    @Environment(AppModel.self) private var model
    @ViewState private var copied = false

    var body: some View {
        Group {
            switch session.certificateState {
            case .unknown(let details): unknown(details)
            case .changed(let approved, let presented): changed(approved, presented)
            case nil: Color.clear.frame(width: 1, height: 1)
            }
        }
        .padding(24).tint(.trustAccent)
        .interactiveDismissDisabled().onExitCommand { session.dismissCertificate() }
    }

    private func unknown(_ c: CertificateDetails) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            TrustHeading(symbol: "questionmark", color: .caution, title: "Fairlead doesn't know this server's certificate",
                         text: "\(session.certificatePlace.host), port \(String(session.certificatePlace.port)). You haven't approved this certificate before, and your Mac doesn't trust it by itself.")
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("SHA-256 fingerprint").fontWeight(.semibold)
                    Spacer()
                    Button(copied ? "Copied" : "Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(c.fingerprint, forType: .string)
                        copied = true
                    }
                    .controlSize(.small)
                }
                fingerprint(c)
            }
            .padding(14).background(.primary.opacity(0.06), in: .rect(cornerRadius: 12))
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 5) {
                fact("Issued to", c.issuedTo)
                fact("Issued by", c.issuedBy)
                if !c.names.isEmpty { fact("For", c.names) }
                if !c.validity.isEmpty { fact("Valid", c.validity) }
                fact("Name", c.nameMatches ? "Matches the host you entered" : "Doesn't match the host you entered", warning: !c.nameMatches)
                ForEach(c.reasons, id: \.self) { fact("Note", $0, warning: true) }
            }
            Text("Compare the fingerprint with one you got from the server itself. If you can't, don't connect. Your username and password have not been sent.")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Trust and Connect") { session.trust(remember: true) }
                Button("Connect Once") { session.trust(remember: false) }
                Spacer()
                Button("Don't Connect") { session.dismissCertificate() }.buttonStyle(.borderedProminent).tint(.trustFill).keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        }
        .frame(width: 540)
    }

    private func changed(_ approved: CertificateDetails, _ presented: CertificateDetails) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            TrustHeading(symbol: "xmark", color: .red, title: "Blocked: the certificate of \(session.name) has changed",
                         text: "\(session.certificatePlace.host) shows a different certificate from the one you trusted. Someone may be intercepting the connection. Fairlead did not connect and did not send your password.")
            HStack(alignment: .top, spacing: 12) {
                box(approved.approvedOn.map { "Trusted since \($0.formatted(date: .long, time: .omitted))" } ?? "Trusted for this session", approved)
                    .background(.primary.opacity(0.06), in: .rect(cornerRadius: 12))
                box("Shown just now", presented).background(.red.opacity(0.14), in: .rect(cornerRadius: 12))
            }
            Text("If you renewed or rebuilt this server, check the new fingerprint on the server first. Then use Forget in the properties panel, and Fairlead will ask you again the next time you connect. You can't continue from here.")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Show in Properties") { model.reveal(session.id); session.dismissCertificate() }.disabled(model.library[session.id] == nil)
                Spacer()
                Button("Close") { session.dismissCertificate() }.buttonStyle(.borderedProminent).tint(.trustFill).keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        }
        .frame(width: 640)
    }

    private func fact(_ title: String, _ value: String, warning: Bool = false) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(verbatim: value).foregroundStyle(warning ? Color.caution : .primary).textSelection(.enabled).lineLimit(3)
        }
    }

    private func box(_ title: String, _ c: CertificateDetails) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).fontWeight(.semibold)
            fingerprint(c)
            Text(verbatim: "Issued by \(c.issuedBy)").font(.callout).foregroundStyle(.secondary).lineLimit(2)
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Already split into rows of eight bytes, so it never wraps by itself.
    private func fingerprint(_ c: CertificateDetails) -> some View {
        Text(verbatim: c.fingerprint).font(.body.monospaced()).fixedSize().textSelection(.enabled)
    }
}
