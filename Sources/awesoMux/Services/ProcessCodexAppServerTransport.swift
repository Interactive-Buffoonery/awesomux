import AwesoMuxBridgeProtocol
import Darwin
import Foundation

// MARK: - ProcessCodexAppServerTransport

/// Real `CodexAppServerTransport`: spawns `codex app-server` and frames JSON-RPC
/// over its stdio as newline-delimited JSON. `CODEX_HOME` is threaded into the
/// child so the session sees the same config home every other Codex call targets.
/// Owns the process lifetime: closed explicitly or on `deinit`.
final class ProcessCodexAppServerTransport: CodexAppServerTransport, @unchecked Sendable {
    private let process: CodexAppServerProcess
    private let inputPipe = Pipe()  // our writes → child stdin
    private let outputPipe = Pipe()  // child stdout → our reads

    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "app.awesomux.codex-stdin", qos: .userInitiated)
    /// Fully extracted lines awaiting `receive()`. A single chunk burst can
    /// carry many frames but the protocol hands them out one call at a time.
    /// Consumed through `bufferedLinesCursor`: `removeFirst()` shifts every
    /// remaining element back a slot, which made draining a K-line burst
    /// O(K²) while pinning the same lock `ingest()` needs.
    private var bufferedLines: [Data] = []
    /// Read position in `bufferedLines`; appends only ever land past it. When
    /// it catches up to the end, the backing array resets so storage does not
    /// grow with total traffic.
    private var bufferedLinesCursor = 0
    /// Violation found by the latest `ingest()`, held while its already-parsed
    /// frames finish delivering: those frames arrived legally, and dropping
    /// them would discard responses that were fully on the wire. Byte offsets
    /// past a violation are meaningless, so `receive()` surfaces this only
    /// after `bufferedLines` drains and never reads another chunk meanwhile —
    /// the same queued-drain shape as `HelperConnection.readFrame`'s
    /// `closeAfterQueuedFrames`.
    private var pendingViolation: FramingViolation?
    /// Bytes after the last newline — a partial line held for the next read.
    private var tail = Data()
    /// When the oldest byte currently in `tail` first arrived, for the
    /// partial-line deadline. `nil` exactly when `tail` is empty.
    private var tailStartedAt: Date?
    private var didClose = false

    #if DEBUG
        // Set before starting receive(); observes the actual blocking-read executor.
        var readStartedForTesting: (@Sendable () -> Void)?
    #endif

    init(
        executable: String,
        codexHome: String,
        arguments: [String] = ["app-server"],
        defaultPath: String = ProcessCommandRunner.defaultToolPath
    ) throws {
        // Resolve against PATH so a bare `codex` (the default binary) works, matching
        // the CLI spawn path in ProcessCommandRunner. An absolute/relative path is
        // tilde-expanded and checked directly. No PATH resolution here would fail
        // every machine that installs codex outside the hard-coded default.
        guard
            let url = ProcessCommandRunner.resolveExecutable(
                executable,
                searchPath: defaultPath,
                homeDirectoryURL: FileManager.default.homeDirectoryForCurrentUser
            )
        else {
            throw CodexAppServerError.appServerUnavailable(
                reason: "codex executable not found at \(executable)"
            )
        }

        let descriptor = inputPipe.fileHandleForWriting.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0,
            fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0,
            fcntl(descriptor, F_SETNOSIGPIPE, 1) == 0
        else {
            throw CodexAppServerError.appServerUnavailable(reason: "Could not configure app-server stdin")
        }

        process = try CodexAppServerProcess(
            executableURL: url,
            arguments: arguments,
            environment: ["PATH=\(defaultPath)", "CODEX_HOME=\(codexHome)"],
            input: inputPipe,
            output: outputPipe
        )
    }

    deinit {
        close()
    }

    func send(_ message: Data) async throws {
        try Task.checkCancellation()
        var framed = message
        framed.append(0x0A)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                writeQueue.async { [self, framed] in
                    do {
                        try writeFrame(framed)
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            // A partially transmitted frame cannot be reused for another RPC.
            self.close()
        }
    }

    /// The serial queue owns stdin through its final close, preventing both
    /// interleaved frames and descriptor reuse while a write/poll is in flight.
    /// No syscall can block indefinitely or occupy a cooperative executor.
    private func writeFrame(_ framed: Data) throws {
        guard !lock.withLock({ didClose }) else { throw CodexAppServerError.connectionClosed }
        let descriptor = inputPipe.fileHandleForWriting.fileDescriptor
        try framed.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                guard !lock.withLock({ didClose }) else { throw CodexAppServerError.connectionClosed }
                let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count > 0 {
                    offset += count
                    continue
                }
                if count < 0, errno == EINTR { continue }
                guard count < 0, errno == EAGAIN else { throw CodexAppServerError.connectionClosed }
                var descriptorState = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                let ready = poll(&descriptorState, 1, 25)
                if ready < 0, errno != EINTR { throw CodexAppServerError.connectionClosed }
                if ready > 0 {
                    let errors = Int16(POLLERR | POLLHUP | POLLNVAL)
                    guard descriptorState.revents & errors == 0,
                        descriptorState.revents & Int16(POLLOUT) != 0
                    else { throw CodexAppServerError.connectionClosed }
                }
            }
        }
    }

    func receive() async throws -> Data? {
        while true {
            if let line = takeBufferedLine() {
                return line
            }
            if let violation = takePendingViolation() {
                close()
                throw CodexAppServerError.malformedResponse(
                    "codex app-server stream framing violated: \(violation)"
                )
            }
            // bufferedLines must be fully drained before reading another
            // chunk — do not batch reads. The buffer's bound is exactly this
            // loop emptying it between reads; batching reads would silently
            // make it unbounded.
            // `availableData` blocks until bytes arrive or EOF. Detached tasks
            // still use the cooperative pool; dispatch the read so a quiet server
            // cannot prevent the client's timeout task from making progress.
            let handle = outputPipe.fileHandleForReading
            #if DEBUG
                let readStarted = readStartedForTesting
            #endif
            let chunk: Data = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    #if DEBUG
                        readStarted?()
                    #endif
                    continuation.resume(returning: handle.availableData)
                }
            }

            if chunk.isEmpty {
                return takeBufferedRemainder()
            }
            ingest(chunk)
        }
    }

    func close() {
        lock.lock()
        let alreadyClosed = didClose
        didClose = true
        lock.unlock()
        guard !alreadyClosed else { return }

        let input = inputPipe.fileHandleForWriting
        writeQueue.async { try? input.close() }
        try? outputPipe.fileHandleForReading.close()
        process.terminate()
    }

    // MARK: - Line buffering (synchronous helpers: NSLock is unavailable from
    // async contexts, so `receive()` never locks inline)

    /// Oldest queued line, or `nil` once drained. Internal so the seam tests
    /// can exercise burst draining directly.
    func takeBufferedLine() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard bufferedLinesCursor < bufferedLines.count else { return nil }
        let line = bufferedLines[bufferedLinesCursor]
        bufferedLinesCursor += 1
        if bufferedLinesCursor == bufferedLines.count {
            bufferedLines.removeAll()
            bufferedLinesCursor = 0
        }
        return line
    }

    /// The stored violation, but only once every frame parsed before it has
    /// been delivered; `nil` while frames remain queued or nothing violated.
    ///
    /// Internal so the seam tests can assert which violation survives a
    /// post-breach chunk without spawning a child and driving `receive()`.
    func takePendingViolation() -> FramingViolation? {
        lock.lock()
        defer { lock.unlock() }
        guard bufferedLinesCursor >= bufferedLines.count, let violation = pendingViolation else {
            return nil
        }
        pendingViolation = nil
        return violation
    }

    /// At EOF, return any trailing unterminated bytes as a final message, or `nil`
    /// once the buffer is fully drained.
    private func takeBufferedRemainder() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard !tail.isEmpty else { return nil }
        let remainder = tail
        tail = Data()
        tailStartedAt = nil
        return remainder
    }

    /// Run the pure framing core over a fresh chunk and store the results.
    /// Frames parsed before a trailing violation queue like any other, while
    /// the violation itself waits in `pendingViolation` for `receive()` to
    /// surface it after the drain. On a violation the framing state is void:
    /// `tail` and `tailStartedAt` reset so nothing stale leaks into any later
    /// parse. Internal so the seam tests can drive chunks in directly.
    func ingest(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        // A violation is terminal: byte offsets past it are meaningless, so
        // anything still arriving cannot be reframed into a trustworthy line.
        // Dropping it keeps the queued pre-violation frames as the last thing
        // the caller sees, and stops a later chunk overwriting the pending
        // violation with its own.
        guard pendingViolation == nil else { return }
        let frames = Self.consume(
            chunk,
            pendingTail: tail,
            tailStartedAt: tailStartedAt,
            now: MonotonicClock.now()
        )
        bufferedLines.append(contentsOf: frames.lines)
        if let violation = frames.violation {
            tail = Data()
            tailStartedAt = nil
            pendingViolation = violation
            return
        }
        tail = frames.tail
        tailStartedAt = frames.tailStartedAt
    }

    // MARK: - Pure consume() core

    /// Hard cap on a single newline-delimited frame from `codex app-server`.
    ///
    /// Forward-looking headroom, not a bound derived from current traffic:
    /// today this path only exchanges small hook-listing and config-write
    /// payloads (`initialize`, `hooks/list`, `config/batchWrite`), but the
    /// framing layer cannot know what future app-server responses carry, and
    /// a bridge-sized cap would drop working responses rather than runaway
    /// streams if that ever grows. 16 MiB bounds memory against newline-less
    /// garbage while leaving room for far larger responses than anything
    /// shipped today. It is the steady bound, not the peak: a split line
    /// completing right at the cap transiently holds roughly 3× the cap
    /// (~48 MiB across the old tail, the combined copy, and the
    /// completed-line copy).
    static let maximumLineByteCount = 16 * 1024 * 1024

    /// How long a partial line may sit without its terminating newline while
    /// bytes are still arriving. Evaluated only inside `consume()` — that is,
    /// only when a chunk actually lands — this guard covers an actively-
    /// dribbling partial line that never completes; it cannot fire for a
    /// fully-silent child, which never gives the check another chance to run.
    /// Silence is the job of `ProcessCodexAppServerClient`'s 30 s
    /// `requestTimeout`, which races every request and force-closes the
    /// transport. Value mirrors `BridgeFrameReader.partialLineDeadline`.
    static let partialLineDeadline: TimeInterval = 10

    /// Which framing guard tripped. Either is unrecoverable protocol state —
    /// byte offsets past the violation are meaningless — so `receive()` closes
    /// the transport instead of trying to resynchronize.
    enum FramingViolation: Equatable, Sendable {
        case unterminatedLineTooLarge
        case partialLineDeadline
    }

    struct ConsumedFrames {
        let lines: [Data]
        let tail: Data
        let tailStartedAt: Date?
        let violation: FramingViolation?
    }

    /// Extract complete newline-delimited frames from fresh bytes plus the
    /// held partial line. Pure: no I/O, no wall-clock reads (`now` injected,
    /// mirroring `AmxStatusFileWatcher.consume` and `BridgeFrameReader.consume`
    /// so the guards are testable without a real process).
    ///
    /// Semantics follow `BridgeFrameReader`: complete lines over
    /// `maximumLineByteCount` are dropped individually (their siblings still
    /// deliver); an *unterminated* accumulation over the cap, or a partial line
    /// older than `partialLineDeadline`, returns a violation and an empty tail.
    /// The buffer is sliced from a moving start index so one burst copies once,
    /// not once per extracted line.
    ///
    /// - Parameters:
    ///   - newBytes: Freshly read bytes from the child's stdout.
    ///   - pendingTail: Partial-line bytes carried over from the previous call.
    ///   - tailStartedAt: When `pendingTail`'s oldest byte arrived; `nil` when
    ///     the tail was empty.
    ///   - now: Injected clock reading for the deadline math.
    static func consume(
        _ newBytes: Data,
        pendingTail: Data,
        tailStartedAt: Date?,
        now: Date
    ) -> ConsumedFrames {
        var buffer = pendingTail
        if buffer.isEmpty {
            buffer = newBytes
        } else {
            buffer.append(newBytes)
        }

        guard !buffer.isEmpty else {
            return ConsumedFrames(lines: [], tail: Data(), tailStartedAt: nil, violation: nil)
        }

        guard let lastNewlineIndex = buffer.lastIndex(of: 0x0A) else {
            // No newline anywhere — the whole buffer is one partial line.
            if buffer.count > maximumLineByteCount {
                return ConsumedFrames(lines: [], tail: Data(), tailStartedAt: nil, violation: .unterminatedLineTooLarge)
            }
            // Deadline only gates a still-incomplete line: bytes in this call
            // that deliver the newline are processed below, never discarded.
            let startedAt = tailStartedAt ?? now
            if now.timeIntervalSince(startedAt) > partialLineDeadline {
                return ConsumedFrames(lines: [], tail: Data(), tailStartedAt: nil, violation: .partialLineDeadline)
            }
            return ConsumedFrames(lines: [], tail: buffer, tailStartedAt: startedAt, violation: nil)
        }

        let completeEnd = buffer.index(after: lastNewlineIndex)
        var lines: [Data] = []
        var lineStart = buffer.startIndex
        while lineStart < completeEnd {
            let newlineIndex = buffer[lineStart...].firstIndex(of: 0x0A)!
            let line = Data(buffer[lineStart..<newlineIndex])
            lineStart = buffer.index(after: newlineIndex)
            // Empty lines carry no frame; oversized-but-complete lines drop
            // like any other malformed line instead of poisoning the stream.
            guard !line.isEmpty, line.count <= maximumLineByteCount else { continue }
            lines.append(line)
        }

        let newTail = Data(buffer[completeEnd...])
        if newTail.count > maximumLineByteCount {
            return ConsumedFrames(lines: lines, tail: Data(), tailStartedAt: nil, violation: .unterminatedLineTooLarge)
        }
        return ConsumedFrames(lines: lines, tail: newTail, tailStartedAt: newTail.isEmpty ? nil : now, violation: nil)
    }
}

/// Owns reaping as well as signaling. Foundation's Process can reap before its
/// termination callback runs, so checking isRunning before a delayed kill is
/// insufficient: that PID may already belong to an unrelated process.
private final class CodexAppServerProcess: @unchecked Sendable {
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
