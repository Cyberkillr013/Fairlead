import Foundation

/// One server to connect to. Everything here has passed the core's checks.
public struct SSHTarget: Sendable, Equatable {
    public let host: String, port: UInt16, user: String

    public init(host: String, port: UInt16, user: String) {
        self.host = host; self.port = port; self.user = user
    }

    public var display: String { user.isEmpty ? host : "\(user)@\(host)" }
}

/// Builds ssh's arguments. They go to the program as a list, never through a shell.
///
/// Options on the command line win over the user's ~/.ssh/config, so that file
/// still works for keys, agents and proxies but can't weaken host key checking.
public enum SSHCommand {
    public static let program = "/usr/bin/ssh"

    /// Options for the real session.
    ///
    /// - Parameter extra: the user's own options, from `sshOptionArguments`. They come
    ///   last and ssh keeps the first value it sees, so they can't replace ours.
    /// - Parameter tunneled: go through the socket given to `environment` instead of
    ///   connecting directly.
    public static func session(_ target: SSHTarget, key: HostKey, knownHosts: String, extra: [String] = [], tunneled: Bool = false) -> [String] {
        signIn(target, key: key, knownHosts: knownHosts, ours: route(tunneled), extra: extra)
    }

    /// Options for a server on the way. It opens no shell there, only `exit`, a way
    /// to the next server.
    static func hop(_ target: SSHTarget, key: HostKey, knownHosts: String, exit: SSHTunnel.Exit, to host: String, port: UInt16,
                    extra: [String] = [], tunneled: Bool) -> [String] {
        let listen = switch exit {
        case .socket(let path): path
        case .port(let port): "127.0.0.1:\(port)"
        case .files: preconditionFailure("not a way to another server")
        }
        // Its own forwards belong to its own session, which may be open too and hold their ports.
        let extra = extra.filter { option in !["LocalForward=", "RemoteForward=", "DynamicForward="].contains { option.hasPrefix($0) } }
        return signIn(target, key: key, knownHosts: knownHosts, ours: route(tunneled) + [
            "LocalForward=\(listen) \(host.contains(":") ? "[\(host)]" : host):\(port)",
            // Without this, ssh would go on although another program has the port.
            "ExitOnForwardFailure=yes",
            "StreamLocalBindMask=0177", "StreamLocalBindUnlink=no", "ClearAllForwardings=no",
            "SessionType=none", "RemoteCommand=none", "RequestTTY=no", "ForkAfterAuthentication=no",
        ], extra: extra)
    }

    /// Options for a file session: ssh carries SFTP between the server and its own
    /// input and output.
    static func files(_ target: SSHTarget, key: HostKey, knownHosts: String, extra: [String] = [], tunneled: Bool) -> [String] {
        signIn(target, key: key, knownHosts: knownHosts, ours: route(tunneled) + [
            "SessionType=subsystem", "RemoteCommand=none", "RequestTTY=no", "ForkAfterAuthentication=no", "StdinNull=no",
            // They belong to a session with a terminal, which may be open too and hold their ports.
            "ClearAllForwardings=yes",
        ], extra: extra) + ["sftp"]
    }

    /// The first of ProxyCommand and ProxyJump wins, so a proxy in the user's ssh
    /// settings can't lead around the tunnel. ssh runs this through a shell, but the
    /// text is fixed: the path is in the environment. Without a socket it just fails.
    private static func route(_ tunneled: Bool) -> [String] {
        tunneled ? ["ProxyCommand=/usr/bin/nc -U \"$FAIRLEAD_TUNNEL_SOCKET\"", "ProxyUseFdpass=no"] : []
    }

    private static func signIn(_ target: SSHTarget, key: HostKey, knownHosts: String, ours: [String], extra: [String]) -> [String] {
        // Plain timing defaults, which the user may set differently.
        let timing = ["ServerAliveInterval=10", "ServerAliveCountMax=3", "ConnectTimeout=15"].filter { ours in
            !extra.contains { $0.prefix { $0 != "=" } == ours.prefix { $0 != "=" } }
        }
        return options(common(knownHosts: knownHosts) + [
            "StrictHostKeyChecking=yes",
            "HostKeyAlgorithms=\(hostKeyAlgorithmsFor(key: key))",
            "NumberOfPasswordPrompts=3",
            // Runs our own helper once signed in, so the app knows. See Askpass.
            "PermitLocalCommand=yes", "LocalCommand=exec \"$SSH_ASKPASS\" --connected",
        ] + ours + timing + extra) + address(target)
    }

    /// Options for a look at the server's host key. It can't sign in, and what it
    /// "accepts" goes to a throwaway file that is only read to show the fingerprint.
    static func probe(_ target: SSHTarget, prefer trusted: HostKey?, knownHosts: String, tunneled: Bool = false) -> [String] {
        options(common(knownHosts: knownHosts) + route(tunneled) + [
            "StrictHostKeyChecking=accept-new", "HashKnownHosts=no",
            "BatchMode=yes", "PreferredAuthentications=none", "PubkeyAuthentication=no",
            "PasswordAuthentication=no", "KbdInteractiveAuthentication=no",
            "PermitLocalCommand=no", "ClearAllForwardings=yes", "SessionType=none", "RequestTTY=no", "ConnectTimeout=15",
        ] + (trusted.map { ["HostKeyAlgorithms=^\(hostKeyAlgorithmsFor(key: $0))"] } ?? []))
        // Not the real username: the server isn't trusted yet.
        + address(SSHTarget(host: target.host, port: target.port, user: "fairlead"))
    }

    private static func common(knownHosts: String) -> [String] {
        [
            "UserKnownHostsFile=\(knownHosts)", "GlobalKnownHostsFile=/dev/null", "KnownHostsCommand=none",
            "HostKeyAlias=\(hostKeyAlias())", "VerifyHostKeyDNS=no", "CheckHostIP=no", "UpdateHostKeys=no",
            // A shared connection would skip the host key check.
            "ControlMaster=no", "ControlPath=none",
            "ForwardAgent=no", "ForwardX11=no",
            // Forwards listen on this Mac only, whatever ~/.ssh/config says.
            "GatewayPorts=no",
            "NoHostAuthenticationForLocalhost=no",
        ] + proxyCheck
    }

    /// Newer versions of ssh have an option that skips the host key check for servers
    /// behind a proxy, even with StrictHostKeyChecking. It must be switched off, but an
    /// ssh that doesn't know it wouldn't start. Only a clear "unknown" leaves it out.
    private static let proxyCheck: [String] = {
        let option = "NoHostAuthenticationForProxyCommand=no"
        let process = Process(), errors = Pipe()
        process.executableURL = URL(filePath: program)
        process.arguments = ["-F", "/dev/null", "-G", "-o", option, "example.invalid"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        guard (try? process.run()) != nil else { return [option] }
        let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return process.terminationStatus != 0 && text.lowercased().contains("bad configuration option") ? [] : [option]
    }()

    private static func options(_ list: [String]) -> [String] { list.flatMap { ["-o", $0] } }

    private static func address(_ target: SSHTarget) -> [String] {
        ["-p", String(target.port)] + (target.user.isEmpty ? [] : ["-l", target.user]) + ["--", target.host]
    }

    /// A short list, so nothing unexpected from the app's environment reaches ssh.
    ///
    /// - Parameter socket: the exit of a tunnel, for arguments made with `tunneled`.
    public static func environment(askpass: Askpass?, through socket: String? = nil) -> [String: String] {
        let inherited = ProcessInfo.processInfo.environment
        var env = ["TERM": "xterm-256color", "LANG": "en_US.UTF-8", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin"]
        for name in ["HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "SSH_AUTH_SOCK"] { env[name] = inherited[name] }
        if let askpass {
            env["SSH_ASKPASS"] = askpass.helper
            env["SSH_ASKPASS_REQUIRE"] = "force"
            env["FAIRLEAD_ASKPASS_SOCKET"] = askpass.socketPath
        }
        if let socket {
            env["FAIRLEAD_TUNNEL_SOCKET"] = socket
            // ssh starts the proxy with it. Anything a login shell's own settings
            // print would end up in the connection.
            env["SHELL"] = "/bin/sh"
        }
        return env
    }
}

/// A folder only this user can open, for one session's files.
public final class PrivateFolder: Sendable {
    public let path: String

    public init() throws {
        // mkdtemp creates it with mode 0700 and a name nobody can guess.
        var template = Array((NSTemporaryDirectory() + "fl-XXXXXXXX").utf8CString)
        guard mkdtemp(&template) != nil else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        path = String(decoding: template.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    public func write(_ text: String, to name: String) throws -> String {
        let file = path + "/" + name
        try Data(text.utf8).write(to: URL(filePath: file), options: .atomic)
        return file
    }

    public func remove() { try? FileManager.default.removeItem(atPath: path) }
    deinit { try? FileManager.default.removeItem(atPath: path) }
}
