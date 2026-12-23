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
        case reconnecting(attempt: Int, of: Int)
        case ended(title: String, detail: String)
    }

    let id: String, name: String
    var options: RDPOptions
    var onTrust: () -> Void = {}
    let screen = RDPScreen()
    private(set) var phase = Phase.connecting
    private(set) var trustedOnce = false
    private(set) var hasException: Bool

    private let certificates: Result<CertificateStore, any Error>
    private let savedPassword: () throws -> String?
    private let savePassword: ((String) throws -> Void)?
    private let maxReconnects: Int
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
    private var reconnects = 0
    /// Goes up with every connection, so late events from an earlier one are ignored.
    private var attempt = 0

    init(id: String, name: String, options: RDPOptions, certificates: Result<CertificateStore, any Error>, maxReconnects: Int = 5,
         guide: TunnelGuide? = nil, resolution: String = "fit", idleMinutes: Int = 0,
         savedPassword: @escaping () throws -> String?, savePassword: ((String) throws -> Void)?) {
        self.id = id; self.name = name; self.options = options; self.certificates = certificates
        self.maxReconnects = maxReconnects; self.savedPassword = savedPassword; self.savePassword = savePassword
        self.guide = guide; self.idleMinutes = idleMinutes
        hasException = options.allowWithoutNLA || options.allowTLS10
        screen.setResolution(resolution)
        screen.view.sharesClipboard = options.sharesClipboard
        guide?.onOpen = { [weak self] socket in
            self?.options.socket = socket
            self?.begin()
        }
        guide?.onEnd = { [weak self] title, detail in
            self?.stop()
            self?.phase = .ended(title: title, detail: detail)
        }
        screen.onResize = { [weak self] in self?.connection?.requestSize(width: $0.width, height: $0.height, scalePercent: $0.scale) }
    }

    // MARK: Connecting

    func start() {
        stop()
        acceptedOnce = nil
        reconnects = 0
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
        reconnects = 0
        connect(password)
    }

    var canSave: Bool { savePassword != nil }

    private func connect(_ password: String) {
        dropConnection()
        attempt += 1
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

        @Sendable func onMain(_ body: @escaping @MainActor (RDPSession) -> Void) {
            Task { @MainActor [weak self] in if let self, current == self.attempt { body(self) } }
        }
        do {
            let connection = try RDPConnection(options, events: RDPEvents(
                certificate: { [weak self] in await self?.judge($0, attempt: current) ?? false },
                signingIn: {},
                connected: { onMain { $0.connected() } },
                closed: { problem in onMain { $0.closed(problem) } },
                pictureChanged: { onMain { $0.screen.refresh() } },
                cursor: { cursor in onMain { $0.screen.show(cursor) } },
                clipboard: { text in onMain { $0.screen.view.receiveClipboard(text) } }))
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
        phase = .connected
        reconnects = 0
        screen.view.connectionReady()
        if let passwordToSave { try? savePassword?(passwordToSave) }
        passwordToSave = nil
        screen.focus()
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
            passwordToSave = nil
            password = nil
            phase = .needsPassword(wrong: true)
        case .lost where phase == .connected || isReconnecting: scheduleReconnect(problem.message)
        case .other where isReconnecting: scheduleReconnect(problem.message)
        case .endedByServer: phase = .ended(title: "Session ended", detail: problem.message)
        default: phase = .ended(title: "Couldn't connect", detail: problem.message)
        }
    }

    private var isReconnecting: Bool { if case .reconnecting = phase { true } else { false } }

    private func scheduleReconnect(_ message: String) {
        guard reconnects < maxReconnects, let password else {
            phase = .ended(title: "Connection lost", detail: message)
            return
        }
        reconnects += 1
        phase = .reconnecting(attempt: reconnects, of: maxReconnects)
        let current = attempt, wait = [1, 2, 4, 8, 15][min(reconnects - 1, 4)]
        Task {
            try? await Task.sleep(for: .seconds(wait))
            if current == attempt, isReconnecting { connect(password) }
        }
    }

    func stop() {
        attempt += 1
        idleTask?.cancel()
        guide?.close()
        options.socket = nil
        refuseCertificate()
        dropConnection()
        password = nil
        passwordToSave = nil
    }

    func giveUp() {
        stop()
        phase = .ended(title: "Disconnected", detail: "")
    }

    private func dropConnection() {
        guard let old = connection else { return }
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
            case .selfSigned: "The server signed it itself. That is common for Windows, so only the fingerprint proves it's the right one"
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
