import Foundation
import Security

/// What to do about the certificate a server shows, before any password is sent.
public enum CertificateAnswer: Equatable, Sendable {
    /// Approved by the user before, or trusted by macOS for exactly this host.
    case accept
    /// Nothing is approved for this server yet: show the details and ask.
    case ask(ServerCertificate, reasons: [CertificateReason])
    /// Not the certificate that was approved. Always refuse, there is no override:
    /// the user has to forget the approved one first.
    case changed(ServerCertificate, approved: ApprovedCertificate)
    case refuse(message: String)
}

public enum CertificateCheck {
    /// Judges one certificate. `flags` are fairlead_rdp.h's FAIRLEAD_RDP_CERT_FLAG_….
    /// Takes the store as it was opened, so that a list that can't be read refuses
    /// everything. May take a moment: don't call it on the main thread.
    public static func judge(der: Data, host: String, port: UInt16, flags: UInt32,
                             store: Result<CertificateStore, any Error>) -> CertificateAnswer {
        judge(der: der, host: host, port: port, flags: flags, store: store, isTrusted: isTrustedBySystem)
    }

    static func judge(der: Data, host: String, port: UInt16, flags: UInt32, store: Result<CertificateStore, any Error>,
                      isTrusted: (Data, String) -> Bool) -> CertificateAnswer {
        let list: CertificateStore
        switch store {
        case .success(let store): list = store
        case .failure(CoreError.TooNew):
            return .refuse(message: "The list of approved certificates was made by a newer version of Fairlead, so the server can't be checked.")
        case .failure:
            return .refuse(message: "The list of approved certificates can't be read, so the server can't be checked.")
        }
        guard let shown = parseCertificate(der: der) else {
            return .refuse(message: "The server's certificate can't be read.")
        }
        let approved: ApprovedCertificate?
        do { approved = try list.lookup(host: host, port: port) } catch {
            return .refuse(message: "The server's address isn't valid, so its certificate can't be checked.")
        }
        return switch judgeCertificate(presented: shown, approved: approved, systemTrusted: isTrusted(der, host), flags: flags) {
        case .systemTrusted, .approved: .accept
        case .unknown(let reasons): .ask(shown, reasons: reasons)
        case .changed(let approved): .changed(shown, approved: approved)
        }
    }

    /// Whether macOS trusts this certificate for exactly this name or address.
    ///
    /// Only the server's own certificate is available, and nothing is fetched. If the
    /// server's authority uses an intermediate that this Mac doesn't have, the answer is
    /// no, and the user is asked.
    public static func isTrustedBySystem(der: Data, host: String) -> Bool {
        isTrusted(der: der, host: host, anchors: nil)
    }

    /// `anchors` replace the system's authorities. For tests only.
    static func isTrusted(der: Data, host: String, anchors: [Data]?) -> Bool {
        var host = host[...]
        while host.last == "." { host.removeLast() }
        // Without a name, the policy would accept a certificate for any host.
        guard !host.isEmpty, host.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }),
              let certificate = SecCertificateCreateWithData(nil, der as CFData) else { return false }
        var made: SecTrust?
        let policy = SecPolicyCreateSSL(true, String(host) as CFString)
        guard SecTrustCreateWithCertificates(certificate, policy, &made) == errSecSuccess, let trust = made,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess else { return false }
        if let anchors {
            let list = anchors.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
            guard SecTrustSetAnchorCertificates(trust, list as CFArray) == errSecSuccess else { return false }
        }
        return SecTrustEvaluateWithError(trust, nil)
    }
}
