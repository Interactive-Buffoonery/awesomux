import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Foundation

extension BridgeAttachPreflight {
    actor ReadyCompletion {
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

    struct InFlight {
        let task: Task<Outcome, Never>
        let readyCompletion: ReadyCompletion?
    }

    struct CurrentGeneration {
        let listener: PreparedListener
        let remote: RemoteTarget
        let controlPath: String
    }

    // MARK: - Live seam defaults

    /// Runs one exec channel over the shared ControlMaster and returns its
    /// stdout. `BoundedCommandRunner` executes the assembled `ssh` command
    /// through the login shell so `-S <ControlPath>` and the piped stdin
    /// behave exactly as the assembly built them.
    static let liveExecChannel: ExecChannel = { command, stdin in
        try await BridgeExecChannel.run(command: command, stdin: stdin)
    }

    /// Binds a listener without starting its accept loop. Callers must inject
    /// a listener factory that also retains a supervisor and drains frames
    /// before starting acceptance.
    static let liveMakeListener: MakeListener = { token, session in
        let connection = try BridgeConnectionActor(
            expectedToken: token,
            expectedSession: session.rawValue
        )
        return PreparedListener(socketPath: connection.socketPath) {
            await connection.shutdown()
        }
    }

    /// The bound local listener and its shutdown hook.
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
}
