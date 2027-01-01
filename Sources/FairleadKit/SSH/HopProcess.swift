import Foundation
import Synchronization

/// An ssh that only forwards, on its own hidden terminal.
///
/// Nothing uses the terminal. But macOS hangs it up when the app goes away for
/// any reason, also a crash, and that ends ssh. Otherwise the way into the other
/// network would stay open with nobody left to close it.
final class HopProcess: Sendable {
    private struct State { var ended = false, terminal: Int32 }
    let pid: pid_t
    private let state: Mutex<State>

    /// - Parameters:
    ///   - data: becomes ssh's input and output, instead of the terminal.
    ///   - onExit: called once, on another thread.
    init(_ arguments: [String], environment: [String: String], log: String, data channel: ByteChannel? = nil, onExit: @escaping @Sendable () -> Void) throws {
        // Everything is made before the fork: afterwards the child may only make system
        // calls, since other threads' locks stay locked in it forever. posix_spawn would
        // avoid that but can't give ssh a terminal that hangs up.
        let argv = Self.strings([SSHCommand.program] + arguments), envp = Self.strings(environment.map { "\($0)=\($1)" })
        let none = UnsafeMutablePointer<sigset_t>.allocate(capacity: 1)
        sigemptyset(none)
        guard let log = strdup(log), let program = strdup(SSHCommand.program) else { throw POSIXError(.ENOMEM) }
        defer {
            for list in [argv, envp] {
                var next = list
                while let text = next.pointee { free(text); next += 1 }
                list.deallocate()
            }
            none.deallocate()
            free(log); free(program)
        }
        let limit = min(getdtablesize(), 65_536) // It can be "unlimited".
        let data = channel?.descriptor ?? -1
        // Open until ssh has its own copy, although nothing below mentions the object.
        defer { withExtendedLifetime(channel) {} }

        var terminal: Int32 = -1
        let pid = forkpty(&terminal, nil, nil, nil)
        if pid == 0 {
            let errors = open(log, O_WRONLY | O_APPEND)
            if errors < 0 { _exit(127) }
            dup2(errors, 2)
            if data >= 0 { dup2(data, 0); dup2(data, 1) }
            // None of the app's other files.
            var file: Int32 = 3
            while file < limit { close(file); file += 1 }
            signal(SIGHUP, SIG_DFL); signal(SIGTERM, SIG_DFL); signal(SIGPIPE, SIG_DFL)
            sigprocmask(SIG_SETMASK, none, nil)
            execve(program, argv, envp)
            _exit(127)
        }
        guard pid > 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        // A session started later must not keep it open.
        _ = fcntl(terminal, F_SETFD, FD_CLOEXEC)
        self.pid = pid
        state = Mutex(State(terminal: terminal))

        Thread.detachNewThread { [self, pid] in
            var info = siginfo_t()
            // Leaves the pid taken until `ended` is set, so `stop` can't hit another process.
            while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) != 0, errno == EINTR {}
            state.withLock {
                waitpid(pid, nil, 0)
                $0.ended = true
                hangUp(&$0)
            }
            onExit()
        }
    }

    /// A C list that ends with nil. The caller frees it.
    private static func strings(_ list: [String]) -> UnsafeMutablePointer<UnsafeMutablePointer<CChar>?> {
        let copy = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: list.count + 1)
        for (i, text) in list.enumerated() { (copy + i).initialize(to: strdup(text)) }
        (copy + list.count).initialize(to: nil)
        return copy
    }

    var isRunning: Bool { state.withLock { !$0.ended } }

    private func hangUp(_ state: inout State) {
        if state.terminal >= 0 { close(state.terminal) }
        state.terminal = -1
    }

    /// What happens to ssh when the app is gone.
    func hangUp() { state.withLock { hangUp(&$0) } }

    func stop() {
        send(SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { self.send(SIGKILL) }
    }

    private func send(_ signal: Int32) { state.withLock { if !$0.ended { kill(pid, signal) } } }
}
