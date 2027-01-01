import SwiftUI
import AppKit
import FairleadKit

/// One remote desktop tab: signs in, checks the certificate, shows the picture and reconnects.
@MainActor @Observable
final class RDPSession: Identifiable {
    enum Phase: Equatable {
        case needsPassword(wrong: Bool)
        case connecting
        case unknownCertificate(CertificateDetails)
        case changedCertificate(approved: CertificateDetails, presented: CertificateDetails)
        case connected
        case reconnecting(RetryPlan)
        case ended(title: String, detail: String)
    }

    let id: String, name: String
    var options: RDPOptions
    var onTrust: () -> Void = {}
    let screen = RDPScreen()
    let files = FileSending()
    /// Files are being dragged over the desktop.
    private(set) var isDropTarget = false
    private(set) var phase = Phase.connecting {
        didSet {
            switch phase {
            case .ended, .changedCertificate: password = nil; passwordToSave = nil
            default: break
            }
            if case .reconnecting = phase {} else { endRetry() } // a question may take longer than a minute
        }
    }
    private(set) var trustedOnce = false
    private(set) var hasException: Bool

    private let certificates: Result<CertificateStore, any Error>
    private let savedPassword: () throws -> String?
    private let savePassword: ((_ username: String, _ password: String) throws -> Void)?
    /// The last picture of a session that dropped, small and only in memory.
    private(set) var lastPicture: NSImage?
    private let reconnectSeconds: Int
    private var wasConnected = false
    /// The server got the password in this try and hasn't let us in yet.
    private var sentPassword = false
    /// The plan that brought the session back last, in case it drops again at once.
    private var lastPlan: RetryPlan?
    /// Waits for the next try. There is never more than one.
    private var retry: Task<Void, Never>?
    private var giveUpTask: Task<Void, Never>?
    /// The SSH connections on the way, if any.
    let guide: TunnelGuide?
    private let idleMinutes: Int
    private var idleTask: Task<Void, Never>?
    private var connection: RDPConnection?
    /// Kept only while the tab is open, so that a dropped connection can come back.
    private var password: String?
    private var passwordToSave: String?
    private var certificateAnswer: CheckedContinuation<Bool, Never>?
    /// The certificate accepted for this session only.
    private var acceptedOnce: Data?
    /// Goes up with every connection, so late events from an earlier one are ignored.
    private var attempt = 0

    init(id: String, name: String, options: RDPOptions, certificates: Result<CertificateStore, any Error>, reconnectSeconds: Int = 60,
         guide: TunnelGuide? = nil, resolution: String = "fit", idleMinutes: Int = 0,
         savedPassword: @escaping () throws -> String?, savePassword: ((_ username: String, _ password: String) throws -> Void)?) {
        self.id = id; self.name = name; self.options = options; self.certificates = certificates
        self.reconnectSeconds = reconnectSeconds; self.savedPassword = savedPassword; self.savePassword = savePassword
        self.guide = guide; self.idleMinutes = idleMinutes
        hasException = options.allowWithoutNLA || options.allowTLS10
        screen.setResolution(resolution)
        screen.view.sharesClipboard = options.sharesClipboard
        guide?.onOpen = { [weak self] socket in
            guard let self else { return }
            self.options.socket = socket
            if isReconnecting, let password { connect(password) } else { begin() }
        }
        guide?.onAsk = { [weak self] in
            // The user decides now, however long that takes.
            self?.giveUpTask?.cancel()
        }
        guide?.onEnd = { [weak self] title, detail, canRetry in
            guard let self else { return }
            self.options.socket = nil
            if canRetry, wasConnected, phase == .connected || isReconnecting {
                keepPicture()
                dropConnection()
                lost(detail)
            } else {
                stop()
                phase = .ended(title: title, detail: detail)
            }
        }
        screen.view.takesFiles = { [weak self] in self?.takesFiles == true }
        screen.view.isSendingFiles = { [weak self] in self?.files.isBusy == true }
        screen.view.awaitsPaste = { [weak self] in self?.files.awaitsPaste == true }
        screen.view.onDrag = { [weak self] in self?.isDropTarget = $0 }
        screen.view.onFiles = { [weak self] in self?.send($0, at: $1) ?? false }
        screen.onResize = { [weak self] in self?.connection?.requestSize(width: $0.width, height: $0.height, scalePercent: $0.scale) }
    }

    /// Whether the user can give files to this desktop. Goes with sharing the clipboard,
    /// because that is how they get there.
    var takesFiles: Bool { phase == .connected && options.sharesClipboard }

    /// - Parameter place: where they were dropped, in the view; `nil` to paste them where the user is.
    @discardableResult
    private func send(_ urls: [URL], at place: NSPoint?) -> Bool {
        guard takesFiles, !urls.isEmpty, let connection else { return false }
        files.send(urls, through: connection) { [weak self] in self?.screen.view.pasteFiles(at: place) }
        return true
    }

    // MARK: Connecting

    func start() {
        stop()
        acceptedOnce = nil
        lastPicture = nil
        wasConnected = false
        lastPlan = nil
        trustedOnce = false
        if let guide {
            phase = .connecting
            guide.open() // comes back in onOpen
        } else { begin() }
    }

    private func begin() {
        password = try? savedPassword()
        if let password, !password.isEmpty, !options.username.isEmpty { connect(password) } else { phase = .needsPassword(wrong: false) }
    }

    func signIn(username: String, password: String, save: Bool) {
        options.username = username
        passwordToSave = save ? password : nil
        connect(password)
    }

    var canSave: Bool { savePassword != nil }

    private func connect(_ password: String) {
        dropConnection()
        attempt += 1
        sentPassword = false
        let current = attempt
        // Never directly instead: that could be another machine entirely.
        guard guide == nil || options.socket != nil else {
            phase = .ended(title: "Couldn't connect", detail: "The way to this server isn't open.")
            return
        }
        self.password = password
        if case .reconnecting = phase {} else { phase = .connecting }
        let size = screen.wantedSize
        options.width = size.width; options.height = size.height; options.scalePercent = size.scale
        options.keyboardLayout = KeyboardLayout.current
        var options = options
        if case .reconnecting(let plan) = phase {
            // One slow try must not use up the whole minute.
            options.timeoutSeconds = UInt32(min(Int(options.timeoutSeconds), max(5, plan.remaining()), 10))
        }

        @Sendable func onMain(_ body: @escaping @MainActor (RDPSession) -> Void) {
            Task { @MainActor [weak self] in if let self, current == self.attempt { body(self) } }
        }
        do {
            let connection = try RDPConnection(options, events: RDPEvents(
                certificate: { [weak self] in await self?.judge($0, attempt: current) ?? false },
                signingIn: { onMain { $0.sentPassword = true } },
                connected: { onMain { $0.connected() } },
                closed: { problem in onMain { $0.closed(problem) } },
                pictureChanged: { onMain { $0.screen.refresh() } },
                cursor: { cursor in onMain { $0.screen.show(cursor) } },
                clipboard: { text in onMain { $0.screen.view.receiveClipboard(text) } },
                filesOffered: { accepted in onMain { $0.files.answered(accepted) } }))
            self.connection = connection
            screen.attach(connection)
            try connection.connect(password: password)
        } catch { closed(error) }
    }

    /// Runs before the username or password is sent. Anything but a clear yes refuses.
    private func judge(_ question: RDPCertificateQuestion, attempt current: Int) async -> Bool {
        guard current == attempt else { return false }
        let host = options.host, port = options.port, store = certificates
        if let acceptedOnce {
            if acceptedOnce == question.der { return true }
            // "Connect once" covers one certificate. Another one after a reconnect is a change.
            if let old = parseCertificate(der: acceptedOnce), let new = parseCertificate(der: question.der) {
                phase = .changedCertificate(approved: CertificateDetails(old), presented: CertificateDetails(new))
            } else {
                phase = .ended(title: "Blocked", detail: "The server's certificate has changed.")
            }
            return false
        }
        let answer = await Task.detached {
            CertificateCheck.judge(der: question.der, host: host, port: port, flags: question.flags, store: store)
        }.value
        guard current == attempt else { return false }
        switch answer {
        case .accept: return true
        case .refuse(let message):
            phase = .ended(title: "Not connected", detail: message)
            return false
        case .changed(let shown, let approved):
            phase = .changedCertificate(approved: CertificateDetails(approved), presented: CertificateDetails(shown))
            return false
        case .ask(let shown, let reasons):
            refuseCertificate()
            phase = .unknownCertificate(CertificateDetails(shown, reasons: reasons))
            pending = question
            return await withCheckedContinuation { certificateAnswer = $0 }
        }
    }
    private var pending: RDPCertificateQuestion?

    func trust(remember: Bool) {
        guard case .unknownCertificate = phase, let question = pending, let answer = certificateAnswer else { return }
        // Another tab may have settled this meanwhile. "Once" is no way around a changed certificate.
        let approved: ApprovedCertificate?
        do { approved = try certificates.get().lookup(host: options.host, port: options.port) } catch {
            phase = .ended(title: "Not connected", detail: userMessage(error))
            return refuseCertificate()
        }
        if let approved, let shown = parseCertificate(der: question.der), approved.sha256 != shown.sha256 {
            phase = .changedCertificate(approved: CertificateDetails(approved), presented: CertificateDetails(shown))
            return refuseCertificate()
        }
        certificateAnswer = nil
        pending = nil
        do {
            if remember {
                guard let certificate = parseCertificate(der: question.der) else { throw ConnectionProblem(message: "The server's certificate can't be read.") }
                try certificates.get().trust(host: options.host, port: options.port, certificate: certificate)
                onTrust()
            } else {
                acceptedOnce = question.der
                trustedOnce = true
            }
            phase = .connecting
            answer.resume(returning: true)
        } catch {
            phase = .ended(title: "Not connected", detail: userMessage(error))
            answer.resume(returning: false)
        }
    }

    func dismissCertificate() {
        switch phase {
        case .unknownCertificate: phase = .ended(title: "Not connected", detail: "You didn't trust the server's certificate.")
        case .changedCertificate: phase = .ended(title: "Blocked", detail: "The server's certificate has changed.")
        default: break
        }
        refuseCertificate()
    }

    private func refuseCertificate() {
        certificateAnswer?.resume(returning: false)
        certificateAnswer = nil
        pending = nil
    }

    private func connected() {
        if case .reconnecting(var plan) = phase {
            plan.isBack()
            lastPlan = plan
        } else { lastPlan = nil }
        phase = .connected
        wasConnected = true
        sentPassword = false
        lastPicture = nil
        endRetry()
        screen.view.connectionReady()
        if let passwordToSave { try? savePassword?(options.username, passwordToSave) }
        passwordToSave = nil
        screen.focusIfFree()
        watchIdle()
    }

    private func watchIdle() {
        idleTask?.cancel()
        guard idleMinutes > 0 else { return }
        screen.view.lastInput = .now
        idleTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled else { return }
                if Date.now.timeIntervalSince(screen.view.lastInput) >= Double(idleMinutes) * 60 {
                    stop()
                    phase = .ended(title: "Disconnected", detail: "Nothing happened for \(idleMinutes) minutes.")
                }
            }
        }
    }

    // MARK: Ending

    private func closed(_ problem: RDPProblem) {
        if phase == .connected { keepPicture() }
        dropConnection()
        switch phase {
        case .ended, .changedCertificate, .needsPassword: return // already explained
        case .unknownCertificate:
            // The server hung up while the user was still comparing fingerprints.
            refuseCertificate()
        default: break
        }
        switch problem.kind {
        case .signIn:
            // Never tried again by itself: a wrong password could lock the account.
            endRetry()
            passwordToSave = nil
            password = nil
            phase = .needsPassword(wrong: true)
        case .endedByServer:
            // Someone signed out, or took over the session. Coming back would fight them.
            finish("Disconnected", problem.message)
        case .lost where phase == .connected: lost(problem.message)
        case _ where isReconnecting: lost(problem.message)
        case .certificateRefused, .cancelled, .lost, .other: finish(wasConnected ? "Disconnected" : "Couldn't connect", problem.message)
        }
    }

    private var isReconnecting: Bool { if case .reconnecting = phase { true } else { false } }

    private func finish(_ title: String, _ detail: String) {
        endRetry()
        phase = .ended(title: title, detail: detail)
    }

    /// The session dropped, or a try to bring it back failed.
    private func lost(_ reason: String) {
        idleTask?.cancel()
        var plan: RetryPlan
        if case .reconnecting(let current) = phase {
            plan = current
            if sentPassword || guide?.sentPassword == true {
                sentPassword = false
                if plan.stopsAfterPassword() {
                    stop()
                    phase = .ended(title: "Disconnected", detail: RetryPlan.passwordAdvice)
                    return
                }
            }
        } else {
            guard password != nil, let new = lastPlan?.continued(reason: reason) ?? RetryPlan(reason: reason, seconds: reconnectSeconds), !new.isOver() else { return finish("Disconnected", reason) }
            plan = new
            giveUpTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(plan.deadline.timeIntervalSinceNow))
                if !Task.isCancelled { self?.giveUp() }
            }
        }
        guard retry == nil else { return }
        guard let wait = plan.next() else { return giveUp() }
        phase = .reconnecting(plan)
        retry = Task { [weak self] in
            try? await Task.sleep(for: wait)
            if !Task.isCancelled { self?.tryAgain() }
        }
    }

    /// Now, instead of waiting for the next try.
    func tryAgain() {
        retry?.cancel()
        retry = nil
        guard isReconnecting, let password else { return }
        if let guide, options.socket == nil { guide.open(again: true) } else { connect(password) }
    }

    private func endRetry() {
        retry?.cancel()
        retry = nil
        giveUpTask?.cancel()
        giveUpTask = nil
    }

    private func keepPicture() { lastPicture = screen.view.snapshot() ?? lastPicture }

    func stop() {
        attempt += 1
        idleTask?.cancel()
        endRetry()
        guide?.close()
        options.socket = nil
        refuseCertificate()
        dropConnection()
        password = nil
        passwordToSave = nil
    }

    /// Stops trying, or stops signing in.
    func giveUp() {
        let reason = if case .reconnecting(let plan) = phase { plan.reason } else { "" }
        stop()
        phase = .ended(title: "Disconnected", detail: reason)
    }

    private func dropConnection() {
        guard let old = connection else { return }
        files.cancel()
        connection = nil
        screen.detach()
        old.disconnect()
        // Freeing waits for the connection's thread, so not here on the main thread.
        Task.detached { _ = old }
    }

    var isLive: Bool { switch phase { case .connected, .reconnecting: true; default: false } }
}

/// What the dialogs show about a certificate. The core has made all text safe to display.
struct CertificateDetails: Equatable {
    let fingerprint: String, issuedTo: String, issuedBy: String
    var validity = "", names = ""
    var nameMatches = true
    /// Why macOS doesn't trust it by itself.
    var reasons: [String] = []
    var approvedOn: Date?

    init(_ c: ServerCertificate, reasons: [CertificateReason] = []) {
        func day(_ ms: UInt64) -> String { Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .long, time: .omitted) }
        fingerprint = certificateFingerprint(sha256: c.sha256)
        issuedTo = c.subject.isEmpty ? "Nobody in particular" : c.subject
        issuedBy = c.issuer.isEmpty ? "Unknown" : c.issuer
        validity = "\(day(c.notBeforeMs)) to \(day(c.notAfterMs))"
        names = c.names.joined(separator: ", ")
        nameMatches = !reasons.contains(.hostMismatch)
        self.reasons = reasons.compactMap {
            switch $0 {
            case .hostMismatch: nil // has its own line
            case .expired: "It has expired"
            case .notYetValid: "It isn't valid yet"
            case .selfSigned: "The server signed it itself. That is common for Windows and for devices on a private network, so only the fingerprint proves it's the right one"
            case .notTrustedBySystem: reasons.contains(.selfSigned) ? nil : "No authority your Mac trusts vouches for it"
            case .other: "It has a problem Fairlead doesn't know"
            }
        }
    }

    init(_ c: ApprovedCertificate) {
        fingerprint = certificateFingerprint(sha256: c.sha256)
        issuedTo = c.subject
        issuedBy = c.issuer
        approvedOn = Date(timeIntervalSince1970: Double(c.sinceMs) / 1000)
    }
}
