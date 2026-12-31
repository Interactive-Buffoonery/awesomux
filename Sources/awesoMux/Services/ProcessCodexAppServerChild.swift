import AwesoMuxBridgeProtocol
import Darwin
import Foundation

/// Owns reaping as well as signaling. Foundation's Process can reap before its
/// termination callback runs, so checking isRunning before a delayed kill is
/// insufficient: that PID may already belong to an unrelated process.
final class CodexAppServerProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t
    private let exitSource: DispatchSourceProcess
    private var terminationRequested = false
    private var escalationComplete = false

    init(executableURL: URL, arguments: [String], environment: [String], input: Pipe, output: Pipe) throws {
        func check(_ status: Int32) throws {
            guard status == 0 else {
                throw CodexAppServerError.appServerUnavailable(reason: String(cString: strerror(status)))
            }
        }
        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawn_file_actions_adddup2(&actions, input.fileHandleForReading.fileDescriptor, STDIN_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, output.fileHandleForWriting.fileDescriptor, STDOUT_FILENO))
        try check(posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0))

        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        // Inherit only the three explicitly configured standard descriptors.
        try check(
            posix_spawnattr_setflags(
                &attributes,
                Int16(
                    POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETPGROUP
                )
            ))
        try check(posix_spawnattr_setpgroup(&attributes, 0))
        var mask = sigset_t()
        sigemptyset(&mask)
        try check(posix_spawnattr_setsigmask(&attributes, &mask))
        var defaults = sigset_t()
        sigfillset(&defaults)
        try check(posix_spawnattr_setsigdefault(&attributes, &defaults))

        let argumentStorage = ([executableURL.path] + arguments).map { strdup($0) }
        let environmentStorage = environment.map { strdup($0) }
        defer {
            argumentStorage.forEach { free($0) }
            environmentStorage.forEach { free($0) }
        }
        guard (argumentStorage + environmentStorage).allSatisfy({ $0 != nil }) else {
            throw CodexAppServerError.appServerUnavailable(reason: "Could not allocate app-server arguments")
        }
        var argv = argumentStorage + [nil]
        var envp = environmentStorage + [nil]
        var child: pid_t = 0
        try check(posix_spawn(&child, executableURL.path, &actions, &attributes, &argv, &envp))
        pid = child
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()

        exitSource = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: .global(qos: .utility))
        // Retain ownership until exit even when the transport has been released.
        exitSource.setEventHandler { [self] in reap() }
        exitSource.activate()
        reap(retryIfRunning: false)
    }

    func terminate() {
        lock.lock()
        guard pid > 1, !terminationRequested else {
            lock.unlock()
            return
        }
        terminationRequested = true
        Darwin.kill(-pid, SIGTERM)
        lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(250)) { [self] in
            lock.lock()
            // Keep the group ID reserved by its leader until escalation completes.
            if pid > 1 { Darwin.kill(-pid, SIGKILL) }
            escalationComplete = true
            lock.unlock()
            reap()
        }
    }

    private func reap(retryIfRunning: Bool = true) {
        lock.lock()
        defer { lock.unlock() }
        guard pid > 1 else { return }
        guard !terminationRequested || escalationComplete else { return }
        var info = siginfo_t()
        var observed: Int32
        repeat {
            observed = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
        } while observed < 0 && errno == EINTR
        guard observed == 0 else { return }
        guard info.si_pid != 0 else {
            guard retryIfRunning else { return }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(10)) { [self] in
                reap()
            }
            return
        }
        if !terminationRequested {
            // A child that exits on its own can still leave pipe-owning descendants.
            Darwin.kill(-pid, SIGKILL)
        }
        var status: Int32 = 0
        var result: pid_t
        repeat {
            result = waitpid(pid, &status, WNOHANG)
        } while result < 0 && errno == EINTR
        guard result != 0 else {
            guard retryIfRunning else { return }
            // NOTE_EXIT can precede the zombie state required by waitpid.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(10)) { [self] in
                reap()
            }
            return
        }
        pid = 0
        exitSource.cancel()
        exitSource.setEventHandler(handler: nil)
    }
}
