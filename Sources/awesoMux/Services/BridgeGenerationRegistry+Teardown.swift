import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Dispatch
import Foundation

extension BridgeGenerationRegistry {
    /// One live bridge generation. Mirrors `BridgeAttachPreflight`'s
    /// `PreparedListener` closure-seam shape (`shutdown: @Sendable () async ->
    /// Void`) rather than reaching into `BridgeConnectionSupervisor` directly:
    /// the closure both performs the listener/actor/supervisor teardown and,
    /// by capturing the supervisor, retains it for the pane's lifetime.
    struct Generation: Sendable {
        let controlPath: String
        let remote: RemoteTarget
        let helperPath: String?
        /// The exact per-attach channel. Its `remoteSocketPath` is byte-for-byte
        /// the value the ledger committed for this generation (both come from the
        /// same mint), and `localSocketPath` — which the ledger does not store —
        /// is the other half of the `-O cancel` pair.
        let channel: BridgeChannel
        /// Tears down this generation's local listener + connection actor +
        /// supervisor. Best-effort, idempotent on the supervisor's side.
        let shutdown: @Sendable () async -> Void
        /// Shared with the attach task while this generation is staged. Quit
        /// requests termination through it and orders cleanup after any remote
        /// mutation that was already active.
        let terminationBarrier: BridgePreflightTerminationBarrier?

        init(
            controlPath: String,
            remote: RemoteTarget,
            channel: BridgeChannel,
            shutdown: @escaping @Sendable () async -> Void,
            terminationBarrier: BridgePreflightTerminationBarrier? = nil,
            helperPath: String? = nil
        ) {
            self.controlPath = controlPath
            self.remote = remote
            self.helperPath = helperPath
            self.channel = channel
            self.shutdown = shutdown
            self.terminationBarrier = terminationBarrier
        }
    }

    func remoteTeardownCommands(for generation: Generation) -> [String] {
        let remoteSocketPath = generation.channel.remoteSocketPath
        return [
            AmxBackend.bridgeReverseForwardCancelCommand(
                controlPath: generation.controlPath,
                remote: generation.remote,
                remoteSocketPath: remoteSocketPath,
                localSocketPath: generation.channel.localSocketPath
            ),
            AmxBackend.bridgeRemoteSocketRemoveCommand(
                controlPath: generation.controlPath,
                remote: generation.remote,
                remoteSocketPath: remoteSocketPath
            ),
            // The state file is per-session (`<session>.json`), so a
            // make-before-break re-mint overwrites it in place — only a GENUINE
            // close leaves it orphaned. Same captured-exact-path discipline as the
            // socket rm above, plus the generation-identity guard: the awaits
            // above suspend long enough for a close-then-reopen successor to
            // publish at this same path, and the builder's grep-guard keeps this
            // delete off the successor's live file.
            AmxBackend.bridgeStateFileRemoveCommand(
                controlPath: generation.controlPath,
                remote: generation.remote,
                stateFilePath: generation.channel.stateFilePath,
                remoteSocketPath: remoteSocketPath
            ),
        ]
    }

    nonisolated static func runRemoteTeardown(
        commands: [String],
        exec: @escaping ExecChannel
    ) async {
        await withTaskGroup(of: Void.self) { group in
            for command in commands {
                group.addTask { _ = try? await exec(command) }
            }
        }
    }
}
