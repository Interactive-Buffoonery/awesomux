import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import GhosttyKit

extension GhosttySurfaceNSView {
    /// Block `createSurfaceIfNeeded` re-entry while the surface is nil
    /// across SSH round trips. The main-actor task awaits remote work off
    /// the main thread and hands the outcome to `finishBridgePreflight`.
    func beginBridgePreflight(baseCommand: String) {
        guard let remote = pane.executionPlan.remoteTarget else {
            // Lost the remote target between the gate and here — fail open.
            finishSurfaceCreation(launch: .bridgeAttach(baseCommand))
            return
        }
        invalidateBridgePreflight()
        lifecycleState.bridgePreflightGeneration &+= 1
        let generation = lifecycleState.bridgePreflightGeneration
        let existingOnly = pane.terminalBackendMetadata.amxAttachDisposition == .existingOnly
        if existingOnly,
            let expectationToken = SessionRecoveryConfirmationCenter.shared.expectationToken(
                for: pane.terminalSessionID
            )
        {
            lifecycleState.recoveryBridgePreflight = (
                generation, pane.terminalSessionID, expectationToken
            )
        }
        commandBridgeEnactor.bridgePreflightInFlight = true
        let controlPath = AmxBackend.sshControlPath()
        let terminalSessionID = pane.terminalSessionID
        let expectedPaneID = paneID
        let expectedWorkspaceSessionID = sessionID
        let preflight = runtime.bridgeAttachPreflight(
            for: terminalSessionID,
            paneID: paneID,
            workspaceSessionID: sessionID,
            sessionStore: sessionStore
        )
        logSurfaceGeometryDiagnostics(event: "surface-create-bridge-preflight-begin")
        let dependencies = lifecycleState.bridgePreflightDependencies
        let statusChannel = commandBridgeEnactor.statusChannel

        let attempt = BridgeAttempt(
            view: self, runtime: runtime, generation: generation, existingOnly: existingOnly, controlPath: controlPath, remote: remote,
            terminalSessionID: terminalSessionID, expectedPaneID: expectedPaneID, expectedWorkspaceSessionID: expectedWorkspaceSessionID,
            preflight: preflight, dependencies: dependencies, statusChannel: statusChannel, baseCommand: baseCommand)
        lifecycleState.bridgePreflightTask = Task { @MainActor in
            await attempt.run()
        }
    }
    @MainActor private struct BridgeAttempt {
        weak var view: GhosttySurfaceNSView?
        let runtime: GhosttyRuntime
        let generation: UInt64
        let existingOnly: Bool
        let controlPath: String
        let remote: RemoteTarget
        let terminalSessionID: TerminalSessionID
        let expectedPaneID: TerminalPane.ID
        let expectedWorkspaceSessionID: TerminalSession.ID
        let preflight: BridgeAttachPreflight
        let dependencies: BridgePreflightDependencies
        let statusChannel: AmxStatusChannel?
        let baseCommand: String

        func run() async {
            let home = await dependencies.resolveRemoteHome(controlPath, remote)
            guard !Task.isCancelled else { return }
            guard let home else {
                // $HOME capture failed → no usable state path → fail open to a
                // no-bridge attach with the base command.

                await view?.finishBridgePreflight(outcome: nil, attempt: self)
                return
            }
            let helperPath = BridgeAttachDecision.helperPath(remoteHome: home)

            let helperSupportsBridge = await verifyHelper(home: home, helperPath: helperPath)
            guard !Task.isCancelled else { return }
            guard helperSupportsBridge else {
                // Missing/incompatible helper identifies the unmanaged or
                // unprepared-target path. Keep the terminal usable, but perform
                // no forward, directory creation, or state-file publication.

                await view?.finishBridgePreflight(outcome: nil, attempt: self)
                return
            }

            let verifiedBrowserHelperPath = await browserHelper(home: home, helperPath: helperPath)
            guard !Task.isCancelled else { return }
            let request = BridgeAttachPreflight.Request(
                session: terminalSessionID,
                remote: remote,
                controlPath: controlPath,
                remoteHome: home,
                helperPath: helperPath,
                commandBuilder: { [terminalSessionID, statusChannel, remote, existingOnly] channel in
                    AmxBackend.bridgeAttachCommand(
                        for: terminalSessionID,
                        status: statusChannel,
                        remote: remote,
                        stateFilePath: channel.stateFilePath,
                        helperPath: helperPath,
                        browserHelperPath: verifiedBrowserHelperPath,
                        existingOnly: existingOnly
                    )
                }
            )
            let outcome = await dependencies.attach(preflight, request)
            guard let view else {
                if case .ready(let channel, _) = outcome {
                    await runtime.discardCommittedBridgeGeneration(
                        session: terminalSessionID,
                        channel: channel,
                        controlPath: controlPath,
                        remote: remote
                    )
                    await dependencies.acknowledgeReady(preflight, channel.token)
                }
                return
            }

            await view.finishBridgePreflight(outcome: outcome, attempt: self, helperPath: helperPath)
        }
        private var isCurrent: Bool {
            guard let view else { return false }
            return view.lifecycleState.bridgePreflightGeneration == generation
                && view.paneID == expectedPaneID
                && view.sessionID == expectedWorkspaceSessionID
                && view.pane.terminalSessionID == terminalSessionID
                && view.pane.executionPlan.remoteTarget == remote

        }
        private func verifyHelper(home: String, helperPath: String) async -> Bool {
            var helperSupportsBridge = await dependencies.helperSupportsBridge(
                controlPath,
                remote,
                helperPath
            )
            guard !Task.isCancelled else { return false }
            if !helperSupportsBridge {
                helperSupportsBridge = await dependencies.offerHelperSetup(
                    controlPath,
                    remote,
                    home,
                    helperPath,
                    view?.window,

                    { isCurrent }
                )
            }

            return helperSupportsBridge
        }
        private func browserHelper(home: String, helperPath: String) async -> String? {
            var browserHelperPath: String?
            if runtime.remoteBrowserSettingsStore?.workspaces.value.remoteBrowserEnabled == true {
                var browserAvailable =
                    (try? await RemoteHelperInstaller.browserCapability(
                        remote: remote,
                        controlPath: controlPath,
                        helperPath: helperPath
                    )) == .supported
                if !browserAvailable {
                    _ = await RemoteHelperInstaller.offerAdditionalSSHFeatures(
                        remote: remote,
                        controlPath: controlPath,
                        remoteHome: home,
                        helperPath: helperPath,
                        window: view?.window,

                        authorityIsCurrent: {
                            isCurrent
                                && runtime.remoteBrowserSettingsStore?.workspaces.value.remoteBrowserEnabled == true
                        },
                        includeBrowser: true
                    )
                    browserAvailable =
                        (try? await RemoteHelperInstaller.browserCapability(
                            remote: remote,
                            controlPath: controlPath,
                            helperPath: helperPath
                        )) == .supported
                }
                guard !Task.isCancelled else { return nil }
                if browserAvailable, runtime.remoteBrowserSettingsStore?.workspaces.value.remoteBrowserEnabled == true {
                    browserHelperPath = RemoteHelperInstaller.browserWrapperPath(helperPath: helperPath)
                }
            }

            return browserHelperPath
        }
    }
    @discardableResult
    func invalidateBridgePreflight() -> Bool {
        guard
            lifecycleState.bridgePreflightTask != nil
                || commandBridgeEnactor.bridgePreflightInFlight
        else {
            return false
        }
        lifecycleState.bridgePreflightGeneration &+= 1
        lifecycleState.bridgePreflightTask?.cancel()
        lifecycleState.bridgePreflightTask = nil
        commandBridgeEnactor.bridgePreflightInFlight = false
        if let recovery = lifecycleState.recoveryBridgePreflight {
            SessionRecoveryConfirmationCenter.shared.cancel(
                recovery.sessionID, expectationToken: recovery.expectationToken
            )
            lifecycleState.recoveryBridgePreflight = nil
        }
        return true
    }

    /// The async preflight's MainActor completion. Clears the in-flight latch,
    /// re-checks the creation guards (state can move during the ssh round trips),
    /// promotes a `ready` generation, then spawns via `finishSurfaceCreation`.
    /// `outcome == nil` is the pre-preflight `$HOME`-capture failure (fail open).
    private func finishBridgePreflight(
        outcome: BridgeAttachPreflight.Outcome?,

        attempt: BridgeAttempt,
        helperPath: String? = nil
    ) async {

        let generation = attempt.generation
        // Keep `bridgePreflightInFlight` true until this method returns so a
        // published live-coordinator Observation cannot re-enter
        // `createSurfaceIfNeeded` while `surface` is still nil.
        defer {
            if lifecycleState.bridgePreflightGeneration == generation {
                if surface == nil {
                    discardPendingSurfaceKeyEvents()
                }
                lifecycleState.bridgePreflightTask = nil
                commandBridgeEnactor.bridgePreflightInFlight = false
                lifecycleState.recoveryBridgePreflight = nil
            }
        }

        guard canComplete(attempt) else {
            cancelRecoveryBridgePreflight(generation: generation)
            if case .ready(let channel, _)? = outcome {
                // A COMMITTED generation (forward up, state file published, trio
                // staged) whose pane is gone must be torn down through the
                // registry, never just dropped. The discard path consumes this
                // generation's exact channel and staged shutdown without replacing
                // a successor already registered for the same session.
                await runtime.discardCommittedBridgeGeneration(
                    session: attempt.terminalSessionID,
                    channel: channel,
                    controlPath: attempt.controlPath,
                    remote: attempt.remote
                )
                await attempt.dependencies.acknowledgeReady(attempt.preflight, channel.token)
            }
            logSurfaceGeometryDiagnostics(event: "surface-create-bridge-preflight-stale")
            return
        }

        await launchBridge(outcome: outcome, attempt: attempt, helperPath: helperPath)
    }
    private func canComplete(_ attempt: BridgeAttempt) -> Bool {
        let generation = attempt.generation
        // The view may have been re-pointed to a DIFFERENT terminal session while
        // the attempt.preflight ran (`update` → `handleSessionRepoint`) — a result minted
        // for the old session must never spawn its stale attach command into the
        // repointed pane, nor register under the new key. The pane may also have
        // genuinely CLOSED: the task deliberately holds only a weak view reference,
        // so the runtime-cache identity check distinguishes "waiting to spawn"
        // from an evicted view that is still reaching its completion boundary.
        // Plus the ordinary entry guards.
        let stale =
            lifecycleState.bridgePreflightGeneration != generation
            || paneID != attempt.expectedPaneID
            || sessionID != attempt.expectedWorkspaceSessionID
            || pane.terminalSessionID != attempt.terminalSessionID
            || pane.executionPlan.remoteTarget != attempt.remote
            || !runtime.isCommandBridgeEnabled
        let canCreate =
            surface == nil
            && runtime.isReady
            && runtime.cachedSurfaceView(for: paneID) === self
            && !commandBridgeEnactor.exitResolutionPending
            && !commandBridgeEnactor.exitProbeInFlight
            && !commandBridgeEnactor.errorLatched

        return !stale && canCreate
    }
    private func launchBridge(outcome: BridgeAttachPreflight.Outcome?, attempt: BridgeAttempt, helperPath: String?) async {
        let baseCommand = attempt.baseCommand
        let generation = attempt.generation
        guard let outcome else {
            logSurfaceGeometryDiagnostics(event: "surface-create-bridge-preflight-failed")
            finishSurfaceCreation(launch: .bridgeAttach(baseCommand))
            return
        }
        guard let command = BridgeAttachDecision.finalCommand(for: outcome, baseCommand: baseCommand) else {
            // .cancelled — a superseding attach owns the pane; spawn nothing.
            cancelRecoveryBridgePreflight(generation: generation)
            logSurfaceGeometryDiagnostics(event: "surface-create-bridge-preflight-cancelled")
            return
        }
        if case .ready(let channel, _) = outcome, let helperPath {
            logSurfaceGeometryDiagnostics(event: "surface-create-bridge-preflight-ready")
            if finishSurfaceCreation(launch: .bridgeAttach(command)) {
                runtime.promoteBridgeGeneration(
                    session: attempt.terminalSessionID,
                    channel: channel,
                    controlPath: attempt.controlPath,
                    remote: attempt.remote,
                    helperPath: helperPath
                )
            } else {
                await runtime.discardCommittedBridgeGeneration(
                    session: attempt.terminalSessionID,
                    channel: channel,
                    controlPath: attempt.controlPath,
                    remote: attempt.remote
                )
            }
            await attempt.dependencies.acknowledgeReady(attempt.preflight, channel.token)
            return
        }
        // A degraded attach still spawns (fail-open). Log its reason separately
        // from ready so the log distinguishes a usable terminal from a live bridge.
        if case .degraded(let reason) = outcome {
            logSurfaceGeometryDiagnostics(
                event: "surface-create-bridge-preflight-degraded-\(reason)"
            )
        }
        finishSurfaceCreation(launch: .bridgeAttach(command))
    }

    private func cancelRecoveryBridgePreflight(generation: UInt64) {
        guard let recovery = lifecycleState.recoveryBridgePreflight,
            recovery.generation == generation
        else { return }
        lifecycleState.recoveryBridgePreflight = nil
        SessionRecoveryConfirmationCenter.shared.cancel(
            recovery.sessionID, expectationToken: recovery.expectationToken
        )
    }

    func clearCommandBridgeStateForLocalShellFallback() {
        invalidateBridgePreflight()
        commandBridgeEnactor.clearStateForLocalShellFallback()
    }

}
