import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Foundation

/// Orders synchronous app-termination cleanup after any remote mutation that
/// an attach already started, while preventing the attach from starting another
/// mutation after termination begins. The approved-quit path awaits this
/// barrier asynchronously before replying to AppKit, so the main thread stays
/// responsive without allowing process exit ahead of cleanup.
final class BridgePreflightTerminationBarrier: @unchecked Sendable {
    enum Terminated: Error {
        case requested
    }

    private let condition = NSCondition()
    private var activeMutationCount = 0
    private var isTerminationRequested = false
    private var cancellation: (@Sendable () -> Void)?

    func installCancellation(_ cancellation: @escaping @Sendable () -> Void) {
        let shouldCancel = condition.withLock {
            self.cancellation = cancellation
            return isTerminationRequested
        }
        if shouldCancel { cancellation() }
    }

    func clearCancellation() {
        condition.withLock { cancellation = nil }
    }

    func requestTermination() {
        let cancellation = condition.withLock {
            isTerminationRequested = true
            return self.cancellation
        }
        cancellation?()
    }

    func performMutation<T: Sendable>(
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        guard beginMutation() else { throw Terminated.requested }
        defer { finishMutation() }
        return try await operation()
    }

    func waitUntilDrained() {
        condition.lock()
        while activeMutationCount > 0 {
            condition.wait()
        }
        condition.unlock()
    }

    func waitUntilDrainedAsync() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                self.waitUntilDrained()
                continuation.resume()
            }
        }
    }

    private func beginMutation() -> Bool {
        condition.withLock {
            guard !isTerminationRequested else { return false }
            activeMutationCount += 1
            return true
        }
    }

    private func finishMutation() {
        condition.withLock {
            activeMutationCount -= 1
            if activeMutationCount == 0 { condition.broadcast() }
        }
    }
}

/// The async make-before-break state machine for one remote-bridge attach.
///
/// One instance owns the serialized attach lifecycle for a single pane: it
/// stands up a fresh transport (mint → bind listener → reverse forward →
/// owner-only admission → atomic state-file publish) entirely before it touches
/// the previous generation, and breaks the old generation only after the
/// publish — the readiness commit. A failure before the commit rolls back
/// only the new resources. A lost acknowledgement can leave the state file
/// pointing at the rolled-back generation (see the publish error path).
///
/// Serialized per pane, single-flight: a second `attach` while one is preparing
/// cancels-and-restarts, mirroring `GhosttySurfaceNSView`'s
/// `pendingSurfaceCreationWorkItem` cancel-then-reschedule. The cancelled run
/// tears down whatever new resources it had staged and never touches the live
/// generation.
actor BridgeAttachPreflight {
    private actor ReadyCompletion {
        private var isComplete = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            guard !isComplete else { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func complete() {
            guard !isComplete else { return }
            isComplete = true
            waiters.forEach { $0.resume() }
            waiters.removeAll()
        }
    }

    private struct InFlight {
        let task: Task<Outcome, Never>
        let readyCompletion: ReadyCompletion?
    }

    private struct CurrentGeneration {
        let listener: PreparedListener
        let remote: RemoteTarget
        let controlPath: String
    }

    /// A bound local listener's socket path and shutdown hook. The preflight
    /// needs no other part of `BridgeConnectionActor`'s interface.
    struct PreparedListener: Sendable {
        let socketPath: String
        let shutdown: @Sendable () async -> Void
    }

    enum DegradedReason: Sendable, Equatable {
        /// `BridgeChannel.mint` returned nil — an unusable remote home.
        case mintFailed
        case listenerFailed
        /// The bridge-ready pane command could not be assembled.
        case commandFailed
        case forwardFailed
        /// The socket failed the owner-only check or the probe itself failed.
        case admissionRejected
        /// The atomic state-file publish failed.
        case publishFailed
    }

    enum Outcome: Sendable, Equatable {
        /// The new generation is live and published; `command` is the
        /// env-prefixed remote command the caller spawns the pane with.
        case ready(channel: BridgeChannel, command: String)
        /// Fail-open to no-bridge; the terminal stays usable. The old
        /// generation, if any, is untouched.
        case degraded(DegradedReason)
        /// A newer attach superseded this one before it committed.
        case cancelled
    }

    struct Request: Sendable {
        let session: TerminalSessionID
        let remote: RemoteTarget
        let controlPath: String
        let remoteHome: String
        let helperPath: String
        /// Builds the pane-spawn command once the channel's state-file path is
        /// minted. Production uses this boundary to put the bridge env wrapper
        /// inside SSH's remote command rather than on the local `amx` process.
        let commandBuilder: @Sendable (BridgeChannel) -> String?
    }

    // Closures with live defaults, not protocols — one real implementation each.
    typealias ExecChannel = @Sendable (_ command: String, _ stdin: Data?) async throws -> Data
    typealias MakeListener = @Sendable (_ token: String, _ session: TerminalSessionID) async throws -> PreparedListener
    typealias StageGeneration =
        @Sendable (
            _ request: Request, _ channel: BridgeChannel, _ listener: PreparedListener,
            _ terminationBarrier: BridgePreflightTerminationBarrier
        ) async -> Void
    typealias UnstageGeneration = @Sendable (_ token: String) async -> Void

    private let ledger: BridgeSocketLedger
    private let execChannel: ExecChannel
    private let makeListener: MakeListener
    private let now: @Sendable () -> Date
    private let stageGeneration: StageGeneration
    private let unstageGeneration: UnstageGeneration

    /// The live generation's listener, retained so the *next* attach can shut
    /// it down after its own publish. The matching remote socket path lives in
    /// the ledger (the deletion authority); this retains the local handle and
    /// original remote identity the ledger cannot recover.
    private var current: CurrentGeneration?
    private var inFlight: InFlight?
    private var readyCompletions: [String: ReadyCompletion] = [:]
    /// Distinguishes "my run finished and nothing superseded it" from "a newer
    /// attach already replaced me" when clearing `inFlight`, without relying on
    /// `Task` identity (which it does not expose).
    private var requestCounter = 0

    init(
        ledger: BridgeSocketLedger,
        now: @escaping @Sendable () -> Date = Date.init,
        execChannel: @escaping ExecChannel = BridgeAttachPreflight.liveExecChannel,
        makeListener: @escaping MakeListener = BridgeAttachPreflight.liveMakeListener,
        stageGeneration: @escaping StageGeneration = { _, _, _, _ in },
        unstageGeneration: @escaping UnstageGeneration = { _ in }
    ) {
        self.ledger = ledger
        self.now = now
        self.execChannel = execChannel
        self.makeListener = makeListener
        self.stageGeneration = stageGeneration
        self.unstageGeneration = unstageGeneration
    }

    /// Runs one attach, serialized against any in-flight attach for this pane.
    /// A concurrent call cancels the predecessor (which unwinds its own staged
    /// resources and resolves `.cancelled`) before this one starts, so two
    /// runs never race on the live generation.
    func attach(_ request: Request) async -> Outcome {
        await attach(request, requiresReadyCompletion: false)
    }

    /// Surface-lifecycle attach variant. A committed `.ready` result keeps its
    /// successor barrier closed until the caller finishes promotion or stale
    /// teardown and acknowledges the channel token.
    func attachForSurfaceLifecycle(_ request: Request) async -> Outcome {
        await attach(request, requiresReadyCompletion: true)
    }

    private func attach(_ request: Request, requiresReadyCompletion: Bool) async -> Outcome {
        guard !Task.isCancelled else { return .cancelled }
        requestCounter += 1
        let myID = requestCounter
        let predecessor = inFlight
        predecessor?.task.cancel()
        let readyCompletion = requiresReadyCompletion ? ReadyCompletion() : nil
        let terminationBarrier = BridgePreflightTerminationBarrier()

        let task = Task { [weak self] in
            // Let the predecessor fully unwind first — its rollback touches
            // only its own staged resources, but serializing keeps the command
            // stream and `current` free of interleaving.
            let predecessorOutcome = await predecessor?.task.value
            if case .ready = predecessorOutcome {
                await predecessor?.readyCompletion?.wait()
            }
            guard let self, !Task.isCancelled else { return Outcome.cancelled }
            return await self.run(request, terminationBarrier: terminationBarrier)
        }
        terminationBarrier.installCancellation { task.cancel() }
        inFlight = InFlight(task: task, readyCompletion: readyCompletion)
        let outcome = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        terminationBarrier.clearCancellation()
        let awaitsReadyCompletion: Bool
        if case .ready(let channel, _) = outcome, let readyCompletion {
            readyCompletions[channel.token] = readyCompletion
            awaitsReadyCompletion = true
        } else {
            awaitsReadyCompletion = false
        }
        // Only the latest requester clears the slot; an older one that a newer
        // attach already superseded must not stomp the newer task's handle.
        guard requestCounter == myID else {
            // A committed result still needs stale-generation cleanup even if a
            // newer attach superseded it; that successor may never publish.
            return outcome
        }
        if !awaitsReadyCompletion {
            inFlight = nil
        }
        return outcome
    }

    func completeReadyOutcome(token: String) async {
        guard let completion = readyCompletions.removeValue(forKey: token) else { return }
        await completion.complete()
        if inFlight?.readyCompletion === completion {
            inFlight = nil
        }
    }

    /// Cancels the active attach and retires this actor only if no replacement
    /// attach arrived while cancellation was unwinding. A replacement reuses
    /// this actor and therefore waits on the predecessor before touching the
    /// shared per-session ledger or state-file path.
    func cancelAndRetireIfIdle() async -> Bool {
        requestCounter += 1
        let retirementID = requestCounter
        let entry = inFlight
        entry?.task.cancel()
        let outcome = await entry?.task.value
        if case .ready = outcome {
            await entry?.readyCompletion?.wait()
        }
        guard requestCounter == retirementID else { return false }
        inFlight = nil
        current = nil
        return true
    }

    // MARK: - Sequence

    private func run(
        _ request: Request,
        terminationBarrier: BridgePreflightTerminationBarrier
    ) async -> Outcome {
        // 1. previousGeneration from the ledger (the fresh-epoch 0 → gen 1 case
        //    is exactly a first attach or a post-restart attach).
        let previousGeneration = await ledger.previousGeneration(for: request.session)

        // 2. Mint. `localSocketPath` is a mint passthrough filled in after the
        //    listener binds below — binding is the live side effect the pure
        //    mint cannot perform, and the listener needs this run's token, so
        //    the token must exist first. Nothing external exists yet, so a mint
        //    failure needs no rollback.
        guard
            let minted = BridgeChannel.mint(
                session: request.session,
                previousGeneration: previousGeneration,
                localSocketPath: "",
                remoteHome: request.remoteHome
            )
        else {
            return .degraded(.mintFailed)
        }
        if Task.isCancelled { return .cancelled }

        // 3. Bind the NEW listener — the first new resource.
        let listener: PreparedListener
        do {
            listener = try await makeListener(minted.token, request.session)
        } catch {
            return Task.isCancelled ? .cancelled : .degraded(.listenerFailed)
        }
        let channel = BridgeChannel(
            token: minted.token,
            gen: minted.gen,
            localSocketPath: listener.socketPath,
            remoteSocketPath: minted.remoteSocketPath,
            stateFilePath: minted.stateFilePath,
            session: minted.session
        )
        guard let readyCommand = request.commandBuilder(channel) else {
            await listener.shutdown()
            return .degraded(.commandFailed)
        }
        if Task.isCancelled {
            await listener.shutdown()
            return .cancelled
        }
        return await stageAndForward(
            request, channel: channel, listener: listener, terminationBarrier: terminationBarrier, readyCommand: readyCommand)
    }

    private func stageAndForward(
        _ request: Request, channel: BridgeChannel, listener: PreparedListener,
        terminationBarrier: BridgePreflightTerminationBarrier, readyCommand: String
    ) async -> Outcome {
        // Make every generation visible to the synchronous app-termination
        // sweep before the first remote mutation. Promotion later moves this
        // exact captured generation into the live session slot; failures remove
        // the staged visibility after rolling their own resources back.
        await stageGeneration(request, channel, listener, terminationBarrier)
        if Task.isCancelled {
            await rollbackNew(request: request, channel: channel, listener: listener)
            return .cancelled
        }

        // 4. Establish the NEW reverse forward.
        do {
            _ = try await terminationBarrier.performMutation {
                try await self.execChannel(
                    AmxBackend.bridgeReverseForwardCommand(
                        controlPath: request.controlPath, remote: request.remote, channel: channel
                    ),
                    nil
                )
            }
        } catch {
            // A timeout can race a forward the master already accepted.
            // Always try to cancel it. An unregistered forward is harmless.
            await rollbackNew(request: request, channel: channel, listener: listener)
            return Task.isCancelled ? .cancelled : .degraded(.forwardFailed)
        }
        if Task.isCancelled {
            await rollbackNew(request: request, channel: channel, listener: listener)
            return .cancelled
        }

        return await admitForward(
            request, channel: channel, listener: listener, terminationBarrier: terminationBarrier, readyCommand: readyCommand)
    }

    private func admitForward(
        _ request: Request, channel: BridgeChannel, listener: PreparedListener,
        terminationBarrier: BridgePreflightTerminationBarrier, readyCommand: String
    ) async -> Outcome {
        // 5. A same-UID process can rebind the socket between this check
        //    and publication. It is already inside the trust boundary,
        //    and the per-attach token still gates every frame.
        let admissionOutput: Data
        do {
            admissionOutput = try await terminationBarrier.performMutation {
                try await self.execChannel(
                    AmxBackend.bridgeRemoteSocketAdmissionCommand(
                        controlPath: request.controlPath, remote: request.remote,
                        remoteSocketPath: channel.remoteSocketPath
                    ),
                    nil
                )
            }
        } catch {
            await rollbackNew(request: request, channel: channel, listener: listener)
            return Task.isCancelled ? .cancelled : .degraded(.admissionRejected)
        }
        if Task.isCancelled {
            await rollbackNew(request: request, channel: channel, listener: listener)
            return .cancelled
        }
        guard
            AmxBackend.bridgeAdmissionPassed(
                statOutput: String(decoding: admissionOutput, as: UTF8.self)
            )
        else {
            await rollbackNew(request: request, channel: channel, listener: listener)
            return .degraded(.admissionRejected)
        }
        return await publishGeneration(
            request, channel: channel, listener: listener, terminationBarrier: terminationBarrier, readyCommand: readyCommand)
    }

    private func publishGeneration(
        _ request: Request, channel: BridgeChannel, listener: PreparedListener,
        terminationBarrier: BridgePreflightTerminationBarrier, readyCommand: String
    ) async -> Outcome {
        // 6. Atomic state-file publish — the readiness commit.
        guard
            let write = AmxBackend.bridgeStateFileWriteCommand(
                controlPath: request.controlPath, remote: request.remote, channel: channel
            )
        else {
            await rollbackNew(request: request, channel: channel, listener: listener)
            return .degraded(.publishFailed)
        }
        do {
            _ = try await terminationBarrier.performMutation {
                try await self.execChannel(write.command, write.stdinData)
            }
        } catch {
            // The remote rename may have succeeded just before ssh died.
            // Rollback can then leave the state file naming the torn-down
            // generation. Its token can't match the previous listener, so
            // frames can't be misdelivered. The next attach republishes.
            await rollbackNew(request: request, channel: channel, listener: listener)
            return Task.isCancelled ? .cancelled : .degraded(.publishFailed)
        }

        // Past the readiness commit the new generation is the published truth;
        // a late cancellation no longer rolls back, and the OLD generation is
        // now broken deliberately.
        let previousEntry = await ledger.commit(
            session: request.session,
            generation: channel.gen,
            remoteSocketPath: channel.remoteSocketPath,
            mintedAt: now()
        )

        // 7. Retire the previous generation. A missing master or rejected
        //    cancel can't undo publication.
        await breakOldGeneration(previousEntry: previousEntry)
        current = CurrentGeneration(
            listener: listener,
            remote: request.remote,
            controlPath: request.controlPath
        )

        return .ready(
            channel: channel,
            command: readyCommand
        )
    }

    /// Rolls back this run's staged forward, listener, and exact minted socket.
    /// Uncommitted paths never enter the ledger, so rollback owns their removal.
    private func rollbackNew(request: Request, channel: BridgeChannel, listener: PreparedListener) async {
        _ = try? await execChannel(
            AmxBackend.bridgeReverseForwardCancelCommand(
                controlPath: request.controlPath, remote: request.remote,
                remoteSocketPath: channel.remoteSocketPath,
                localSocketPath: channel.localSocketPath
            ),
            nil
        )
        _ = try? await execChannel(
            AmxBackend.bridgeRemoteSocketRemoveCommand(
                controlPath: request.controlPath,
                remote: request.remote,
                remoteSocketPath: channel.remoteSocketPath
            ),
            nil
        )
        await listener.shutdown()
        await unstageGeneration(channel.token)
    }

    /// Cancels the previous forward, removes its remote socket by the exact
    /// ledger path, and closes its listener. The old listener handle lives in
    /// `current`; the old remote path comes from the ledger entry `commit` just
    /// replaced — the pairing is exact (a live `current` implies a prior commit
    /// for this session in this run). All three steps are best-effort.
    private func breakOldGeneration(previousEntry: BridgeSocketLedger.Entry?) async {
        guard let oldGeneration = current else { return }
        // Revoke the old token locally at the readiness commit before any slow
        // SSH cleanup. The remote commands use captured paths and do not need a
        // live listener; keeping it open would let a superseded helper continue
        // sending authenticated frames while cancel/rm waits on the network.
        await oldGeneration.listener.shutdown()
        if let previousEntry {
            // Cancel-the-old-forward and rm-the-old-socket act on the same
            // already-known old path, neither reads the other's result, both
            // best-effort — so run them concurrently rather than serializing
            // two ssh round trips on the make-before-break path that gates the
            // pane spawn. Both ride the same ControlMaster,
            // which handles concurrent local clients fine.
            let exec = execChannel
            let cancelCommand = AmxBackend.bridgeReverseForwardCancelCommand(
                controlPath: oldGeneration.controlPath, remote: oldGeneration.remote,
                remoteSocketPath: previousEntry.remoteSocketPath,
                localSocketPath: oldGeneration.listener.socketPath
            )
            let removeCommand = AmxBackend.bridgeRemoteSocketRemoveCommand(
                controlPath: oldGeneration.controlPath, remote: oldGeneration.remote,
                remoteSocketPath: previousEntry.remoteSocketPath
            )
            async let cancel: Void = { _ = try? await exec(cancelCommand, nil) }()
            async let remove: Void = { _ = try? await exec(removeCommand, nil) }()
            _ = await (cancel, remove)
        }
    }

    // MARK: - Live seam defaults

    /// Runs one exec channel over the shared ControlMaster and returns its
    /// stdout. `BoundedCommandRunner` executes the assembled `ssh` command
    /// through the login shell so `-S <ControlPath>` and the piped stdin
    /// behave exactly as the assembly built them.
    private static let liveExecChannel: ExecChannel = { command, stdin in
        try await BridgeExecChannel.run(command: command, stdin: stdin)
    }

    /// Binds a listener without starting its accept loop. Callers must inject
    /// a listener factory that also retains a supervisor and drains frames
    /// before starting acceptance.
    private static let liveMakeListener: MakeListener = { token, session in
        let connection = try BridgeConnectionActor(
            expectedToken: token,
            expectedSession: session.rawValue
        )
        return PreparedListener(socketPath: connection.socketPath) {
            await connection.shutdown()
        }
    }
}
