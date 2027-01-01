// Run by ssh, not by people. Passes ssh's question to the Fairlead window that
// started it, and the answer back to ssh. Prints nothing else and stores nothing.
import Darwin

func ask(_ message: [UInt8]) -> [UInt8]? {
    guard let path = getenv("FAIRLEAD_ASKPASS_SOCKET") else { return nil }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let length = strlen(path)
    guard length < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyMemory(from: UnsafeRawBufferPointer(start: path, count: length)) }
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard connected == 0, write(fd, message, message.count) == message.count else { return nil }
    shutdown(fd, SHUT_WR)

    var reply: [UInt8] = [], buffer = [UInt8](repeating: 0, count: 1024)
    while reply.count <= 8192 {
        let n = read(fd, &buffer, buffer.count)
        if n <= 0 { break }
        reply += buffer[..<n]
    }
    return reply.first == 1 ? Array(reply.dropFirst()) : nil
}

signal(SIGPIPE, SIG_IGN)
let argument = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ""
if argument == "--connected" {
    _ = ask(Array("C".utf8))
    exit(0)
}
guard let answer = ask(Array("Q".utf8) + Array(argument.utf8.prefix(4000))) else { exit(1) }
let line = answer + [UInt8(ascii: "\n")]
exit(write(STDOUT_FILENO, line, line.count) == line.count ? 0 : 1)
