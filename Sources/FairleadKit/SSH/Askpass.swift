import Foundation

/// Answers ssh's questions privately.
///
/// ssh runs a small helper for each question ("Password:"). The helper asks this
/// object over a Unix socket in a private folder and passes the answer to ssh
/// through a pipe. So a password is never in an argument, an environment variable
/// or a file, and never typed into the terminal where a server could echo it.
public final class Askpass: Sendable {
    public struct Request: Sendable {
        public enum Kind: Sendable, Equatable { case question(String), connected }
        public let kind: Kind
        /// The helper process that asks. Check it with `isDescendant` before answering.
        public let pid: pid_t
    }

    public let helper: String
    public let socketPath: String
    private let descriptor: Int32
    private let source: any DispatchSourceRead
    private let folder: PrivateFolder

    /// - Parameter answer: returns the answer, or `nil` to refuse.
    public init(helper: String, folder: PrivateFolder, answer: @escaping @Sendable (Request) async -> String?) throws {
        self.helper = helper
        self.folder = folder
        socketPath = folder.path + "/ask"

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { close(fd); throw POSIXError(.ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(socketPath, 0o600) == 0, listen(fd, 4) == 0 else { close(fd); throw POSIXError(.EIO) }
        descriptor = fd
        // A session started later must not inherit it.
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "fairlead.askpass"))
        let expected = helper
        source.setEventHandler {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            guard let request = Self.read(client, helper: expected) else { close(client); return }
            Task {
                let reply = await answer(request)
                // 1 and the answer, or 0 for "no answer".
                Self.write(client, reply.map { [1] + Array($0.utf8) } ?? [0])
                // Ends the reply even if another process holds a copy of this socket.
                shutdown(client, SHUT_RDWR)
                close(client)
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
    }

    deinit { source.cancel() }
    public func stop() { source.cancel() }

    private static func read(_ client: Int32, helper: String) -> Request? {
        var on: Int32 = 1, wait = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))

        var uid = uid_t(), gid = gid_t(), pid = pid_t()
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getpeereid(client, &uid, &gid) == 0, uid == getuid(),
              getsockopt(client, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0,
              ProcessTree.path(of: pid) == ProcessTree.canonical(helper) else { return nil }

        var message: [UInt8] = [], buffer = [UInt8](repeating: 0, count: 1024)
        while message.count <= 8192 {
            let n = Darwin.read(client, &buffer, buffer.count)
            if n < 0 { return nil }
            if n == 0 { break }
            message += buffer[..<n]
        }
        switch message.first {
        case UInt8(ascii: "C"): return Request(kind: .connected, pid: pid)
        case UInt8(ascii: "Q"): return Request(kind: .question(String(decoding: message.dropFirst(), as: UTF8.self)), pid: pid)
        default: return nil
        }
    }

    private static func write(_ client: Int32, _ bytes: [UInt8]) {
        var sent = 0
        while sent < bytes.count {
            let n = bytes[sent...].withUnsafeBytes { Darwin.write(client, $0.baseAddress, $0.count) }
            if n <= 0 { return }
            sent += n
        }
    }
}

public enum ProcessTree {
    static func path(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return canonical(String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
    }

    static func canonical(_ path: String) -> String { URL(filePath: path).resolvingSymlinksInPath().path }

    /// Whether `pid` was started by `ancestor`, directly or through a proxy or shell.
    public static func isDescendant(_ pid: pid_t, of ancestor: pid_t) -> Bool {
        var current = pid
        for _ in 0..<8 where ancestor > 1 {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(current, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
            current = pid_t(bitPattern: info.pbi_ppid)
            if current == ancestor { return true }
            if current <= 1 { return false }
        }
        return false
    }
}

/// Tells ssh's questions apart.
public struct SSHQuestion: Sendable, Equatable {
    /// Safe to show: no control characters, limited length.
    public let text: String
    /// The server's account password, as opposed to a key passphrase or a one-time code.
    public let isAccountPassword: Bool
    /// Hide what is typed.
    public let isSecret: Bool

    public init(_ prompt: String) {
        let clean = prompt.unicodeScalars.filter { $0 == "\n" || !CharacterSet.controlCharacters.contains($0) }.prefix(600)
        text = String(String.UnicodeScalarView(clean)).trimmingCharacters(in: .whitespacesAndNewlines)
        // Exactly the two ways ssh asks for it, compared before any clean-up. Anything
        // else is shown to the user, so a server can't talk the saved password out of
        // the app with its own wording. ssh names the server by our alias, so a jump
        // host (which has its own name) can't get the password either.
        let account = prompt.wholeMatch(of: /[^\s()']+@([^\s()']+)'s password: ?/)?.output.1
            ?? prompt.wholeMatch(of: /\([^\s()]+@([^\s()]+)\) [Pp]assword: ?/)?.output.1
        isAccountPassword = account.map(String.init) == hostKeyAlias()
            && !prompt.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        isSecret = !text.contains("yes/no")
    }
}
