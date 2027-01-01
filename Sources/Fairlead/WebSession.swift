import SwiftUI
import WebKit
import FairleadKit

/// One web tab: a page in macOS's own WebKit. Nothing it stores outlives the tab.
@MainActor @Observable
final class WebSession: NetSession, CertificateAsker {
    /// The browser's sign-in box, as opposed to a form on a page.
    struct SignIn: Equatable {
        let id = UUID()
        var wrong: Bool
        /// Whether the page that asks is encrypted. Not every page of an HTTPS connection is.
        var isEncrypted: Bool
        /// There is a saved password, but it would travel unencrypted.
        var offersSaved = false
    }

    private(set) var view: WKWebView?
    private(set) var signIn: SignIn?
    /// What the address line shows.
    private(set) var url: URL?
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var isLoading = false
    private(set) var isFullyEncrypted = true
    /// Why the last page didn't load, once the session works.
    private(set) var problem: String?
    /// A page without encryption that an encrypted one wants to go on to.
    private(set) var unencryptedPage: URL?
    var onTrust: () -> Void = {}

    private let page: String
    private let certificates: Result<CertificateStore, any Error>
    /// Leaves out the default sign-in's password where it would travel unencrypted.
    private let savedPassword: (_ encrypted: Bool) throws -> String?
    private let savePassword: ((_ username: String, _ password: String) throws -> Void)?
    private var guardian: WebGuardian?
    private var proxy: TunnelProxy?
    private var watchers: [NSKeyValueObservation] = []
    /// Goes up with every start, so late answers from an earlier try are ignored.
    private var attempt = 0
    /// The certificate in question.
    private var shown: Data?
    /// The certificate accepted for this session only.
    private var acceptedOnce: Data?
    private var answer: ((URLSession.AuthChallengeDisposition, URLCredential?) -> Void)?
    /// Where the saved password went already: to encrypted pages, to others, or both.
    private var usedSavedPassword: Set<Bool> = []
    private var toSave: (username: String, password: String)?
    /// The user agreed that this tab may leave encryption behind.
    private var allowsUnencrypted: Bool

    init(_ place: Place, page: String, guide: TunnelGuide?, certificates: Result<CertificateStore, any Error>,
         savedPassword: @escaping (_ encrypted: Bool) throws -> String?, savePassword: ((_ username: String, _ password: String) throws -> Void)?) {
        self.page = page; self.certificates = certificates; self.savedPassword = savedPassword; self.savePassword = savePassword
        allowsUnencrypted = !place.kind.isEncrypted
        super.init(place, guide: guide)
    }

    /// The server's name in addresses. Behind a tunnel it can be a stand-in.
    private var browserHost: String { proxy?.browserHost ?? place.host }

    private var home: URL? {
        let host = browserHost.contains(":") ? "[\(browserHost)]" : browserHost
        return URL(string: "\(place.kind == .https ? "https" : "http")://\(host):\(place.port)\(page.isEmpty ? "/" : page)")
    }

    var canSave: Bool { savePassword != nil }
    override var trustedOnce: Bool { acceptedOnce != nil || super.trustedOnce }

    override var isAsking: Bool { signIn != nil || unencryptedPage != nil }

    override var warning: String? {
        guard let url else { return nil }
        if place.kind == .https, url.scheme == "http" { return "This page isn't encrypted: others on the network can read it" }
        if place.kind == .https, !isFullyEncrypted { return "Parts of this page aren't encrypted" }
        if let host = url.host(percentEncoded: false), host.lowercased() != browserHost.lowercased() { return "This page is on another server: \(host)" }
        return nil
    }

    // MARK: Connecting

    override func open(_ endpoint: Endpoint) {
        drop()
        let current = attempt
        guard let socket = endpoint.socket else { return load(seconds: endpoint.timeoutSeconds, through: nil) }
        Task {
            do {
                let proxy = try await TunnelProxy(to: place.host, port: place.port, through: socket)
                guard current == attempt else { return proxy.stop() }
                let rules = try await Self.compile(proxy.rules)
                guard current == attempt, let rules else { return proxy.stop() }
                self.proxy = proxy
                load(seconds: endpoint.timeoutSeconds, through: (proxy, rules))
            } catch { if current == attempt { lost(userMessage(error)) } }
        }
    }

    /// WebKit keeps compiled rules in a file, and these have the server's name in them. The
    /// rules go on working without it.
    private static func compile(_ rules: String) async throws -> WKContentRuleList? {
        let store = WKContentRuleListStore.default(), name = rulesPrefix + UUID().uuidString
        let list = try await store?.compileContentRuleList(forIdentifier: name, encodedContentRuleList: rules)
        try? await store?.removeContentRuleList(forIdentifier: name)
        return list
    }

    static let rulesPrefix = "fairlead-tunnel-"

    /// Version 0.2.0 left a file for every web page that was opened through SSH.
    static func removeOldRules() async {
        let store = WKContentRuleListStore.default()
        for name in await store?.availableIdentifiers() ?? [] where name.hasPrefix("tunnel-") { try? await store?.removeContentRuleList(forIdentifier: name) }
    }

    /// WebRTC connects to other computers without asking the proxy or the rules, so a page
    /// could get around the tunnel. WebKit has a switch for it that isn't in its
    /// documentation. Without that switch, Lockdown Mode turns WebRTC off, and more with it.
    static func closeDirectConnections(_ configuration: WKWebViewConfiguration) {
        if configuration.preferences.responds(to: NSSelectorFromString("_setPeerConnectionEnabled:")) {
            configuration.preferences.setValue(false, forKey: "peerConnectionEnabled")
        } else {
            configuration.defaultWebpagePreferences.isLockdownModeEnabled = true
        }
    }

    private func load(seconds: UInt32, through tunnel: (proxy: TunnelProxy, rules: WKContentRuleList)?) {
        guard let home else { return finish("Couldn't connect", "The address isn't valid.") }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        if let tunnel {
            configuration.websiteDataStore.proxyConfigurations = [tunnel.proxy.configuration]
            configuration.userContentController.add(tunnel.rules)
            Self.closeDirectConnections(configuration)
        }
        // It would ask another company about the addresses of the user's servers.
        configuration.preferences.isFraudulentWebsiteWarningEnabled = false
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 600), configuration: configuration)
        let guardian = WebGuardian(self)
        view.navigationDelegate = guardian
        view.uiDelegate = guardian
        view.allowsBackForwardNavigationGestures = true
        view.allowsMagnification = true
        self.view = view
        self.guardian = guardian
        watchers = [
            view.observe(\.url) { [weak self] view, _ in MainActor.assumeIsolated { self?.refresh(view) } },
            view.observe(\.isLoading) { [weak self] view, _ in MainActor.assumeIsolated { self?.refresh(view) } },
            view.observe(\.canGoBack) { [weak self] view, _ in MainActor.assumeIsolated { self?.refresh(view) } },
            view.observe(\.canGoForward) { [weak self] view, _ in MainActor.assumeIsolated { self?.refresh(view) } },
            view.observe(\.hasOnlySecureContent) { [weak self] view, _ in MainActor.assumeIsolated { self?.refresh(view) } },
        ]
        view.load(URLRequest(url: home, timeoutInterval: Double(seconds)))
    }

    private func refresh(_ view: WKWebView) {
        guard view === self.view else { return }
        url = view.url
        canGoBack = view.canGoBack
        canGoForward = view.canGoForward
        isLoading = view.isLoading
        isFullyEncrypted = view.hasOnlySecureContent || view.isLoading
    }

    override func drop() {
        attempt += 1
        cancelSignIn()
        watchers = []
        view?.stopLoading()
        view?.navigationDelegate = nil
        view?.uiDelegate = nil
        view?.removeFromSuperview()
        view = nil
        guardian = nil
        proxy?.stop()
        proxy = nil
        url = nil
        problem = nil
        unencryptedPage = nil
        usedSavedPassword = []
        toSave = nil
    }

    override func start() {
        acceptedOnce = nil
        super.start()
    }

    // MARK: The address line

    func goHome() { if let home { problem = nil; view?.load(URLRequest(url: home)) } }
    func goBack() { problem = nil; view?.goBack() }
    func goForward() { problem = nil; view?.goForward() }
    func reload() {
        problem = nil
        if view?.url == nil { goHome() } else { view?.reload() }
    }
    func stopLoading() { view?.stopLoading() }

    func continueUnencrypted() {
        guard let page = unencryptedPage else { return }
        unencryptedPage = nil
        allowsUnencrypted = true
        view?.load(URLRequest(url: page))
    }
    func stayEncrypted() {
        unencryptedPage = nil
        if phase != .connected { finish("Not connected", "The server only offers this page without encryption.") }
    }

    // MARK: What WebKit reports

    fileprivate func pageStarted() { problem = nil }
    fileprivate func pageArrived() { if phase != .connected { opened() } }

    /// Whether an answer can be shown. Behind a tunnel it must have come through it.
    fileprivate func accepts(_ response: URLResponse) -> Bool {
        guard guide != nil, proxy?.wasUsed != true, ["http", "https"].contains(response.url?.scheme) else { return true }
        finish("Blocked", "The page didn't come through the SSH connection, so it may be from another computer.")
        return false
    }

    fileprivate func answered(status: Int) {
        guard status != 401, let (username, password) = toSave else { return }
        toSave = nil
        try? savePassword?(username, password)
    }

    fileprivate func pageFailed(_ error: any Error) {
        let error = error as NSError
        // Stopped on purpose, or turned into a download.
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return }
        if error.domain == "WebKitErrorDomain", error.code == 102 { return }
        guard case .connected = phase else {
            switch phase {
            case .connecting, .reconnecting: if unencryptedPage == nil { lost(guide?.unreachable ?? error.localizedDescription) }
            default: break
            }
            return
        }
        problem = guide?.unreachable ?? error.localizedDescription
    }

    fileprivate func pageCrashed() { if phase == .connected { problem = "The page stopped working." } }

    /// Whether the tab may go to this page. Only web pages: a page must not open other apps.
    fileprivate func allows(_ url: URL?, isMain: Bool) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased() else { return false }
        if !isMain { return ["http", "https", "about", "blob", "data"].contains(scheme) }
        if guide != nil, ["http", "https"].contains(scheme), url.host(percentEncoded: false)?.lowercased() != browserHost.lowercased() || port(of: url) != Int(place.port) {
            problem = "Only \(place.host), port \(place.port), can be reached through \(guide?.server.name ?? "SSH"). This page is on \(url.host(percentEncoded: false) ?? ""), port \(port(of: url))"
            return false
        }
        if scheme == "http", !allowsUnencrypted {
            unencryptedPage = url
            return false
        }
        return ["http", "https", "about", "blob"].contains(scheme)
    }

    private func port(of url: URL) -> Int { url.port ?? (url.scheme?.lowercased() == "http" ? 80 : 443) }

    private func isThisServer(_ space: URLProtectionSpace) -> Bool {
        !space.isProxy() && space.host.lowercased() == browserHost.lowercased() && space.port == Int(place.port)
    }

    fileprivate func challenged(_ challenge: URLAuthenticationChallenge, _ reply: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        switch space.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            // Other servers get exactly what macOS trusts.
            guard isThisServer(space), let trust = space.serverTrust else { return reply(.performDefaultHandling, nil) }
            let current = attempt, host = place.host, port = place.port, shown = ShownTrust(trust)
            Task {
                let (answer, der) = await CertificateCheck.judge(shown, host: host, port: port, store: certificates)
                guard current == attempt else { return reply(.cancelAuthenticationChallenge, nil) }
                if judge(answer, der) { reply(.useCredential, URLCredential(trust: shown.trust)) } else { reply(.cancelAuthenticationChallenge, nil) }
            }
        case NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest:
            guard isThisServer(space) else { return reply(.cancelAuthenticationChallenge, nil) }
            ask(challenge, reply)
        case NSURLAuthenticationMethodClientCertificate: reply(.performDefaultHandling, nil)
        default: reply(.rejectProtectionSpace, nil)
        }
    }

    // MARK: The certificate

    private func judge(_ answer: CertificateAnswer, _ der: Data) -> Bool {
        if let acceptedOnce {
            if acceptedOnce == der { return true }
            // "Connect once" covers one certificate. Another one is a change.
            if let old = parseCertificate(der: acceptedOnce), let new = parseCertificate(der: der) {
                block(approved: CertificateDetails(old), presented: CertificateDetails(new))
            } else { finish("Blocked", "The server's certificate has changed.") }
            return false
        }
        switch answer {
        case .accept: return true
        case .refuse(let message): finish("Not connected", message)
        case .changed(let presented, let approved): block(approved: CertificateDetails(approved), presented: CertificateDetails(presented))
        case .ask(let certificate, let reasons):
            shown = der
            pause(.unknownCertificate(CertificateDetails(certificate, reasons: reasons)))
        }
        return false
    }

    private func block(approved: CertificateDetails, presented: CertificateDetails) {
        drop()
        pause(.changedCertificate(approved: approved, presented: presented))
    }

    var certificatePlace: (host: String, port: UInt16) { (place.host, place.port) }
    var certificateState: CertificateState? {
        switch phase {
        case .unknownCertificate(let details): .unknown(details)
        case .changedCertificate(let approved, let presented): .changed(approved: approved, presented: presented)
        default: nil
        }
    }

    func trust(remember: Bool) {
        guard case .unknownCertificate = phase, let shown, let certificate = parseCertificate(der: shown) else { return }
        do {
            let store = try certificates.get()
            // Another tab may have settled this meanwhile. "Once" is no way around a changed certificate.
            if let approved = try store.lookup(host: place.host, port: place.port), approved.sha256 != certificate.sha256 {
                return block(approved: CertificateDetails(approved), presented: CertificateDetails(certificate))
            }
            if remember {
                try store.trust(host: place.host, port: place.port, certificate: certificate)
                onTrust()
            } else { acceptedOnce = shown }
        } catch { return finish("Not connected", userMessage(error)) }
        self.shown = nil
        pause(.connecting)
        goHome() // the same view, whose load was stopped before anything was sent
    }

    func dismissCertificate() {
        switch phase {
        case .unknownCertificate: finish("Not connected", "You didn't trust the server's certificate.")
        case .changedCertificate: finish("Blocked", "The server's certificate has changed.")
        default: break
        }
    }

    // MARK: Signing in

    private func ask(_ challenge: URLAuthenticationChallenge, _ reply: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        // What counts is this page. The connection's kind says nothing about it: an HTTPS
        // page can lead to one without encryption on the same server and port.
        let isEncrypted = challenge.protectionSpace.protocol == NSURLProtectionSpaceHTTPS
        let saved = (try? savedPassword(isEncrypted)) ?? nil
        toSave = nil // asked again, so the last one was wrong
        cancelSignIn()
        if let saved, !place.username.isEmpty, !usedSavedPassword.contains(isEncrypted), challenge.previousFailureCount == 0 {
            if isEncrypted {
                usedSavedPassword.insert(true) // once only, or a stale password could lock the account
                return reply(.useCredential, URLCredential(user: place.username, password: saved, persistence: .forSession))
            }
            signIn = SignIn(wrong: false, isEncrypted: false, offersSaved: true)
        } else {
            signIn = SignIn(wrong: challenge.previousFailureCount > 0 || usedSavedPassword.contains(isEncrypted), isEncrypted: isEncrypted)
        }
        if case .reconnecting = phase { pause(.connecting) }
        answer = reply
    }

    func sendSaved() {
        guard let signIn, let password = (try? savedPassword(signIn.isEncrypted)) ?? nil else { return declineSaved() }
        usedSavedPassword.insert(signIn.isEncrypted)
        send(place.username, password)
    }

    /// Back to typing one.
    func declineSaved() { signIn = SignIn(wrong: false, isEncrypted: signIn?.isEncrypted ?? false) }

    func signIn(username: String, password: String, save: Bool) {
        if save { toSave = (username, password) }
        send(username, password)
    }

    private func send(_ username: String, _ password: String) {
        let reply = answer
        answer = nil
        signIn = nil
        reply?(.useCredential, URLCredential(user: username, password: password, persistence: .forSession))
    }

    /// Shows what the server has to say to someone who doesn't sign in.
    func cancelSignIn() {
        let reply = answer
        answer = nil
        signIn = nil
        reply?(.performDefaultHandling, nil)
    }
}

#if DEBUG
extension WebSession {
    /// For the website's pictures: another name for the same server.
    func showForPicture(host: String) {
        place = Place(id: place.id, name: place.name, kind: place.kind, host: host, port: 443, username: place.username)
        url = URL(string: "http://\(host)/")
    }
}
#endif

/// Decides what a page may do. Kept by the session, because WebKit doesn't.
@MainActor
final class WebGuardian: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    private weak var session: WebSession?
    init(_ session: WebSession) { self.session = session }

    func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard session?.allows(action.request.url, isMain: action.targetFrame?.isMainFrame ?? true) == true else { return .cancel }
        return action.shouldPerformDownload ? .download : .allow
    }

    func webView(_ view: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard session?.accepts(response.response) == true else { return .cancel }
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse { session?.answered(status: http.statusCode) }
        return response.canShowMIMEType ? .allow : .download
    }

    func webView(_ view: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if let session { session.challenged(challenge, completionHandler) } else { completionHandler(.cancelAuthenticationChallenge, nil) }
    }

    func webView(_ view: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { session?.pageStarted() }
    func webView(_ view: WKWebView, didCommit navigation: WKNavigation!) { session?.pageArrived() }
    func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { session?.pageFailed(error) }
    func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { session?.pageFailed(error) }
    func webViewWebContentProcessDidTerminate(_ view: WKWebView) { session?.pageCrashed() }

    /// A link that wants a new window opens in the same tab.
    func webView(_ view: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil { view.load(action.request) }
        return nil
    }

    func webView(_ view: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision { .deny }

    // MARK: The page's own dialogs

    private func alert(_ frame: WKFrameInfo, _ message: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "\(frame.securityOrigin.host) says"
        alert.informativeText = String(message.prefix(2000))
        return alert
    }

    private func show(_ alert: NSAlert, over view: WKWebView) async -> Bool {
        guard let window = view.window else { return false }
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }

    func webView(_ view: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
        _ = await show(alert(frame, message), over: view)
    }

    func webView(_ view: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
        let alert = alert(frame, message)
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        return await show(alert, over: view)
    }

    func webView(_ view: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo) async -> String? {
        let alert = alert(frame, prompt), field = NSTextField(string: defaultText ?? "")
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        return await show(alert, over: view) ? field.stringValue : nil
    }

    func webView(_ view: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        guard let window = view.window else { return nil }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.message = "Choose what to send to \(frame.securityOrigin.host)"
        return await panel.beginSheetModal(for: window) == .OK ? panel.urls : nil
    }

    // MARK: Downloads

    func webView(_ view: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.delegate = self }
    func webView(_ view: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { download.delegate = self }

    /// The user chooses the place, and macOS marks the file as downloaded.
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        guard let window = session?.view?.window else { return nil }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedFilename
        guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url else { return nil }
        // WebKit wants to make the file itself. The panel asked whether to replace an old one.
        try? FileManager.default.removeItem(at: url)
        return url
    }

    func download(_ download: WKDownload, didReceive challenge: URLAuthenticationChallenge,
                  completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if let session { session.challenged(challenge, completionHandler) } else { completionHandler(.cancelAuthenticationChallenge, nil) }
    }

    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) { session?.pageFailed(error) }
}

struct WebSessionView: View {
    let session: WebSession
    @Environment(\.colorScheme) private var windowScheme

    var body: some View {
        VStack(spacing: 0) {
            bar
            Divider()
            ZStack {
                Color(nsColor: .textBackgroundColor)
                if let view = session.view { WebContainer(view: view).id(ObjectIdentifier(view)) }
            }
            .overlay(alignment: .top) { if let problem = session.problem { banner(problem) } }
        }
        .overlay { card.environment(\.colorScheme, windowScheme) }
    }

    private var bar: some View {
        HStack(spacing: 2) {
            IconButton("Back", "chevron.left") { session.goBack() }.disabled(!session.canGoBack)
            IconButton("Forward", "chevron.right") { session.goForward() }.disabled(!session.canGoForward)
            if session.isLoading { IconButton("Stop", "xmark") { session.stopLoading() } } else { IconButton("Reload", "arrow.clockwise") { session.reload() } }
            IconButton("Start Page", "house") { session.goHome() }
            // Whole and unshortened at the start, because that is where the server's name is.
            Text(verbatim: session.url?.absoluteString ?? session.place.host).lineLimit(1).truncationMode(.tail).textSelection(.enabled)
                .foregroundStyle(.secondary).padding(.horizontal, 12).frame(maxWidth: .infinity, alignment: .leading).frame(height: 26)
                .background(.primary.opacity(0.07), in: .capsule).padding(.leading, 6).padding(.trailing, 8).accessibilityLabel("Address")
        }
        .font(.app(.callout)).padding(.horizontal, 6).frame(height: 38)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func banner(_ problem: String) -> some View {
        HStack {
            Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.caution)
            Spacer()
            Button("Try Again") { session.reload() }
        }
        .padding(12).background(Color(nsColor: .windowBackgroundColor)).overlay(alignment: .bottom) { Divider() }
    }

    @ViewBuilder private var card: some View {
        if let page = session.unencryptedPage {
            VStack(alignment: .leading, spacing: 14) {
                TrustHeading(symbol: "lock.open.fill", color: .caution, title: "Go on without encryption?",
                             text: "The next page, on \(page.host(percentEncoded: false) ?? "another server"), isn't encrypted. Others on the network could read and change it, also passwords you type there.")
                HStack {
                    Button("Go On") { session.continueUnencrypted() }
                    Spacer()
                    Button("Stay Here") { session.stayEncrypted() }.buttonStyle(.borderedProminent).tint(.trustFill).keyboardShortcut(.defaultAction)
                }
                .controlSize(.large)
            }
            .modifier(Card())
        } else if let signIn = session.signIn {
            if signIn.offersSaved {
                PlainPasswordPrompt(place: session.place, protocolName: ItemKind.http.title, hop: session.guide?.server.name, onSend: { session.sendSaved() }, onDecline: { session.declineSaved() })
            } else {
                NetSignInPrompt(place: session.place, wrong: signIn.wrong, warnsAboutHTTP: !signIn.isEncrypted, canSave: session.canSave,
                                onSignIn: { session.signIn(username: $0, password: $1, save: $2) }, onCancel: { session.cancelSignIn() }).id(signIn.id)
            }
        }
    }
}

private struct WebContainer: NSViewRepresentable {
    let view: WKWebView
    func makeNSView(context: Context) -> WKWebView { view }
    func updateNSView(_ view: WKWebView, context: Context) {}
}

/// How the questions in a tab look.
struct Card: ViewModifier {
    var width: CGFloat = 440

    func body(content: Content) -> some View {
        content.padding(20).frame(width: width)
            .background(Color(nsColor: .windowBackgroundColor), in: .rect(cornerRadius: 18))
            .shadow(radius: 30, y: 10).tint(.trustAccent).systemFont()
    }
}

/// Asks for a username and password, and says so if they would travel unencrypted.
struct NetSignInPrompt: View {
    let place: NetSession.Place, wrong: Bool
    /// The server's own words about that.
    var reason = ""
    /// The page that asks isn't encrypted.
    var warnsAboutHTTP = false
    let canSave: Bool
    /// For servers that only have a password.
    var wantsUsername = true
    let onSignIn: (_ username: String, _ password: String, _ save: Bool) -> Void, onCancel: () -> Void
    @ViewState private var username = ""
    @ViewState private var password = ""
    @ViewState private var save = false
    @FocusState private var focus: Focus?
    private enum Focus { case username, password }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Sign in to \(place.host)").font(.headline)
            if wrong { Text(wantsUsername ? "Signing in failed. Check the username and password." : "Signing in failed. Check the password.").foregroundStyle(.red) }
            if !reason.isEmpty { Text(verbatim: "The server says: \(reason)").font(.callout).foregroundStyle(.secondary).lineLimit(3) }
            if warnsAboutHTTP {
                Label("HTTP isn't encrypted. Others on the network can read this password.", systemImage: "lock.open.fill")
                    .foregroundStyle(Color.caution).fixedSize(horizontal: false, vertical: true)
            }
            if wantsUsername { TextField("Username", text: $username).focused($focus, equals: .username) }
            SecureField("Password", text: $password).focused($focus, equals: .password).onSubmit(go)
            if canSave { Toggle("Save password in Keychain", isOn: $save) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel).keyboardShortcut(.cancelAction)
                Button("Sign In", action: go).buttonStyle(.borderedProminent).tint(.trustFill).keyboardShortcut(.defaultAction).disabled(!isComplete)
            }
        }
        .textFieldStyle(.roundedBorder).controlSize(.large)
        .modifier(Card(width: 380))
        .onAppear {
            username = place.username
            focus = wantsUsername && username.isEmpty ? .username : .password
        }
    }

    private var isComplete: Bool { !password.isEmpty && (!wantsUsername || !username.isEmpty) }

    private func go() {
        guard isComplete else { return }
        let secret = password
        password = ""
        onSignIn(username, secret, save)
    }
}
