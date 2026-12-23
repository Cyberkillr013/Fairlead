/// A parsed "user@host" entry.
///
/// Hosts and users later end up as arguments to ssh, so anything that could be
/// read as an option (a leading "-") or that isn't a plain name is refused here.
public struct QuickConnect: Equatable, Sendable {
    public let user: String?
    public let host: String

    public init?(_ text: String) {
        let trimmed = text.split(whereSeparator: \.isWhitespace)
        guard trimmed.count == 1, let entry = trimmed.first else { return nil }
        let host: Substring
        if let at = entry.lastIndex(of: "@") {
            let user = entry[..<at]
            guard !user.isEmpty, user.first != "-",
                  user.unicodeScalars.allSatisfy({ Self.isPlain($0) || "_@\\+$".unicodeScalars.contains($0) }) else { return nil }
            self.user = String(user)
            host = entry[entry.index(after: at)...]
        } else {
            self.user = nil
            host = entry
        }
        guard Self.isValidHost(String(host)) else { return nil }
        self.host = String(host)
    }

    public static func isValidHost(_ host: String) -> Bool {
        guard host.utf8.count <= 253, let first = host.unicodeScalars.first,
              first != "-", first != ".",
              host.unicodeScalars.allSatisfy({ isPlain($0) || $0 == ":" }) else { return false }
        return host.unicodeScalars.contains { isPlain($0) && $0 != "-" && $0 != "." }
    }

    private static func isPlain(_ s: Unicode.Scalar) -> Bool {
        s.isASCII && (s.properties.isAlphabetic || s.properties.numericType != nil || s == "-" || s == ".")
    }
}
