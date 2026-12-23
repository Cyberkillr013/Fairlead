import Foundation

public struct ProbeError: Error, Equatable {
    public let message: String
}

/// Finds out which host key a server shows, without signing in.
///
/// It uses ssh itself, so it takes the same route as the real connection,
/// including any proxy in the user's ssh settings or a tunnel.
public enum HostKeyProbe {
    public static func run(_ target: SSHTarget, trusted: HostKey? = nil, through socket: String? = nil) async throws -> HostKey {
        try await Task.detached { try look(target, trusted, socket) }.value
    }

    private static func look(_ target: SSHTarget, _ trusted: HostKey?, _ socket: String?) throws -> HostKey {
        let folder = try PrivateFolder()
        defer { folder.remove() }
        let file = try folder.write("", to: "seen"), log = try folder.write("", to: "log")

        let process = Process()
        process.executableURL = URL(filePath: SSHCommand.program)
        process.arguments = SSHCommand.probe(target, prefer: trusted, knownHosts: file, tunneled: socket != nil)
        process.environment = SSHCommand.environment(askpass: nil, through: socket)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = try FileHandle(forWritingTo: URL(filePath: log))
        try process.run()

        let deadline = Date.now + 25
        // Stop as soon as ssh has noted the key. A server that lets anyone in would
        // otherwise keep the connection open until the deadline.
        while process.isRunning, .now < deadline, (try? String(contentsOfFile: file, encoding: .utf8))?.hasSuffix("\n") != true { usleep(20_000) }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()

        if let text = try? String(contentsOfFile: file, encoding: .utf8), let key = parsePresentedKey(knownHosts: text) { return key }
        throw ProbeError(message: explain((try? String(contentsOfFile: log, encoding: .utf8)) ?? ""))
    }

    /// ssh's own last line, made safe to show.
    static func explain(_ log: String) -> String {
        let line = log.split(whereSeparator: \.isNewline).last { !$0.hasPrefix("Warning:") } ?? ""
        let clean = String(line.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(200).map(Character.init))
        return clean.isEmpty ? "The server didn't answer." : clean
    }
}
