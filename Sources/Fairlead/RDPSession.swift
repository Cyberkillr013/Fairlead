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
    let screen = RDPScreen()
    private(set) var phase = Phase.connecting
    private(set) var trustedOnce = false
    private(set) var hasException: Bool

    private let certificates: any CertificateRules
    private let savedPassword: () throws -> String?
    private let savePassword: ((String) throws -> Void)?
    private let maxReconnects: Int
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

    init(id: String, name: String, options: RDPOptions, certificates: any CertificateRules, maxReconnects: Int = 5,
         savedPassword: @escaping () throws -> String?, savePassword: ((String) throws -> Void)?) {
        self.id = id; self.name = name; self.options = options; self.certificates = certificates
        self.maxReconnects = maxReconnects; self.savedPassword = savedPassword; self.savePassword = savePassword
        hasException = options.allowWithoutNLA || options.allowTLS10
        screen.onResize = { [weak self] in self?.connection?.requestSize(width: $0.width, height: $0.height, scalePercent: $0.scale) }
    }

    // MARK: Connecting

    func start() {
        stop()
        acceptedOnce = nil
        reconnects = 0
        trustedOnce = false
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
                cursor: { cursor in onMain { $0.screen.show(cursor) } }))
            self.connection = connection
            screen.attach(connection)
            try connection.connect(password: password)
        } catch { closed(error) }
    }

    /// Runs before the username or password is sent. Anything but a clear yes refuses.
    private func judge(_ question: RDPCertificateQuestion, attempt current: Int) async -> Bool {
        guard current == attempt else { return false }
        if let acceptedOnce { return acceptedOnce == question.der || block(question) }
        switch certificates.verdict(for: question) {
        case .trusted: return true
        case .refused(let reason):
            phase = .ended(title: "Not connected", detail: reason)
            return false
        case .changed(let approved, let presented):
            phase = .changedCertificate(approved: approved, presented: presented)
            return false
        case .unknown(let details):
            phase = .unknownCertificate(details)
            pending = question
            return await withCheckedContinuation { certificateAnswer = $0 }
        }
    }
    private var pending: RDPCertificateQuestion?

    /// "Connect once" covers one certificate. Another one after a reconnect is a change.
    private func block(_ question: RDPCertificateQuestion) -> Bool {
        if let acceptedOnce, let old = certificates.details(of: acceptedOnce, for: question), let new = certificates.details(of: question.der, for: question) {
            phase = .changedCertificate(approved: old, presented: new)
        } else {
            phase = .ended(title: "Blocked", detail: "The server's certificate has changed.")
        }
        return false
    }

    func trust(remember: Bool) {
        guard case .unknownCertificate = phase, let question = pending, let answer = certificateAnswer else { return }
        certificateAnswer = nil
        pending = nil
        do {
            if remember { try certificates.approve(question) } else { acceptedOnce = question.der; trustedOnce = true }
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
        if let passwordToSave { try? savePassword?(passwordToSave) }
        passwordToSave = nil
        screen.focus()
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

/// What the dialogs show about a certificate. All text is already safe to display.
struct CertificateDetails: Equatable {
    var fingerprint: String
    var issuedTo: String, issuedBy: String
    var validity = ""
    var nameMatches = true
    /// Why macOS doesn't trust it by itself.
    var reasons: [String] = []
    var approvedOn: Date?
}

enum CertificateVerdict {
    case trusted, unknown(CertificateDetails), changed(approved: CertificateDetails, presented: CertificateDetails), refused(String)
}

@MainActor
protocol CertificateRules {
    func verdict(for question: RDPCertificateQuestion) -> CertificateVerdict
    func approve(_ question: RDPCertificateQuestion) throws
    func details(of der: Data, for question: RDPCertificateQuestion) -> CertificateDetails?
}

/// Until the real rules are connected, no certificate is good enough.
struct RefuseAllCertificates: CertificateRules {
    func verdict(for question: RDPCertificateQuestion) -> CertificateVerdict { .refused("Certificate checks aren't available in this build.") }
    func approve(_ question: RDPCertificateQuestion) throws { throw ConnectionProblem(message: "Certificate checks aren't available in this build.") }
    func details(of der: Data, for question: RDPCertificateQuestion) -> CertificateDetails? { nil }
}
