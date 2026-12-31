import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import GhosttyKit

extension GhosttySurfaceNSView {
    func createSurfaceIfNeeded() {
        if pane.isBrowser {
            guard surface == nil, runtime.terminalBrowserLaunchCommands[paneID] != nil else { return }
            finishSurfaceCreation(launch: .localShell)
            return
        }
        let commandBridgeEnabled = runtime.isCommandBridgeEnabled

        reconcileBridgeAvailability(commandBridgeEnabled: commandBridgeEnabled)
        guard surface == nil,
            runtime.isReady,
            !commandBridgeEnactor.exitResolutionPending,
            !commandBridgeEnactor.exitProbeInFlight,
            !commandBridgeEnactor.bridgePreflightInFlight,
            !commandBridgeEnactor.errorLatched
        else {
            return
        }

        lifecycleState.pendingSurfaceCreationWorkItem?.cancel()
        lifecycleState.pendingSurfaceCreationWorkItem = nil
        lifecycleState.coldStartCreationState = ColdStartSurfaceCreationState()
        lifecycleState.windowFrameSettleState = WindowFrameSettleState()
        logSurfaceGeometryDiagnostics(event: "surface-create-before")
        // The enactor decides attach-vs-local-shell, mints/arms the status
        // channel on attach, and clears bridge state on fallback. A nil command
        // with the bridge enabled means the bundled `amx` was missing — the one
        // fallback sub-case worth a diagnostic (bridge-disabled fallback is
        // expected and silent).
        let launch = commandBridgeEnactor.prepareAttach(
            for: pane,
            bridgeEnabled: commandBridgeEnabled
        )
        if commandBridgeEnabled, launch.command == nil {
            logSurfaceGeometryDiagnostics(event: "surface-create-bridge-command-missing")
        }
        if commandBridgeEnactor.errorLatched {
            // The entry guard above already required `errorLatched == false` to
            // reach `prepareAttach`, so a true value here can only have come
            // from THIS call: `.remoteUnavailable` (ADR-0022 trust boundary — a
            // remote-tagged pane whose attach command couldn't be built), or the
            // defensive nameless-plan guard in the `.remoteOwnedAttach` arm.
            // Either way this must not fall through to
            // `createSurface(command: nil)`, which would
            // spawn a silent, typable LOCAL shell masquerading as the remote
            // host. Leave the pane blank + latched; the top-of-function guard
            // blocks re-creation until the latch clears.
            logSurfaceGeometryDiagnostics(event: "surface-create-remote-unavailable-latched")
            return
        }

        // A local-amx remote pane takes the
        // async make-before-break bridge preflight instead of the synchronous
        // spawn. Local panes, remote-owned carriers and direct-SSH fallback
        // use synchronous surface creation without managed bridge helpers.
        let shouldRunBridgePreflight = BridgeAttachDecision.shouldRunPreflight(
            bridgeEnabled: commandBridgeEnabled,
            executionPlan: pane.executionPlan,
            attachCommandAvailable: launch.command != nil,
            errorLatched: commandBridgeEnactor.errorLatched
        )
        if shouldRunBridgePreflight, case .bridgeAttach(let baseCommand) = launch {
            beginBridgePreflight(baseCommand: baseCommand)
            return
        }

        finishSurfaceCreation(launch: launch)
    }

    private func reconcileBridgeAvailability(commandBridgeEnabled: Bool) {
        if lifecycleState.bridgePreflightTask != nil,
            !BridgeAttachDecision.shouldRunPreflight(
                bridgeEnabled: commandBridgeEnabled,
                executionPlan: pane.executionPlan,
                attachCommandAvailable: true,
                errorLatched: commandBridgeEnactor.errorLatched
            )
        {
            invalidateBridgePreflight()
        }
        // Don't clear when an error is already latched: for a remote pane with the
        // bridge disabled, `prepareAttach` latches `.remoteUnavailable` and defers
        // `markError()` one runloop hop. `surface` stays nil, so later layout
        // passes (cold-start settle, resize) re-enter here; an unconditional clear
        // would reset `errorLatched`, re-run prepareAttach, and schedule a second
        // markError() — a duplicate "Session error" VoiceOver announcement.
        //
        // Nor for a remote-owned pane at all: its session lives on the far host,
        // so the global bridge toggle says nothing about it, and the clear would
        // discard the session id (plus its recovery record and progress) that
        // `handleProcessExit` needs to treat a dropped ssh as an error instead of
        // a silent close.
        if !commandBridgeEnabled, !commandBridgeEnactor.errorLatched, !commandBridgeEnactor.exitProbeInFlight,
            pane.executionPlan.remoteOwnedExecution == nil
        {
            clearCommandBridgeStateForLocalShellFallback()
        }

    }

    /// The synchronous spawn + post-create bookkeeping, shared by the local /
    /// bridge-off path (called inline from `createSurfaceIfNeeded`) and the async
    /// bridge preflight's ready/degraded completion. `launch` carries the exact
    /// spawn string — the env-prefixed remote command on a live bridge, the
    /// bare attach command on a degraded/no-bridge attach, the ssh `zmx attach`
    /// on a remote-owned pane, or nothing for a plain local shell — plus which
    /// kind it is, which is what `applyPostSpawnPaneState` forks on.
    @discardableResult
    func finishSurfaceCreation(
        launch: SurfaceLaunchCommand,
        checkedBrowserBridge: TerminalBrowserBridge? = nil
    ) -> Bool {
        if checkedBrowserBridge == nil, let pending = runtime.terminalBrowserLaunchCommands[paneID] {

            validateBrowserLaunch(pending, launch: launch)
            return false
        }
        if pane.isBrowser, runtime.terminalBrowserLaunchCommands[paneID] == nil { return false }
        let isRecoveryAttach =
            if case .bridgeAttach = launch {
                pane.terminalBackendMetadata.amxAttachDisposition == .existingOnly
            } else {
                false
            }

        return spawnSurface(launch: launch, checkedBrowserBridge: checkedBrowserBridge, isRecoveryAttach: isRecoveryAttach)
    }
    private func validateBrowserLaunch(_ pending: GhosttyRuntime.TerminalBrowserLaunch, launch: SurfaceLaunchCommand) {
        guard !pending.checkingExecutable, pending.rollback == nil || !runtime.isCommandBridgeEnabled,
            let bridge = runtime.terminalBrowserSettings?.activeBridge
        else { return }
        runtime.terminalBrowserLaunchCommands[paneID]?.checkingExecutable = true
        Task { @MainActor [weak self] in
            let executableIsCurrent = await bridge.validateExecutable()
            guard let self, self.surface == nil, let settings = self.runtime.terminalBrowserSettings,
                settings.activeBridge === bridge,
                self.runtime.terminalBrowserLaunchCommands[self.paneID]?.deadline == pending.deadline
            else { return }
            if executableIsCurrent, pending.shouldLaunch?() != false {
                self.finishSurfaceCreation(launch: launch, checkedBrowserBridge: bridge)
            } else {
                self.runtime.expireTerminalBrowserLaunch(self.paneID)
                if !executableIsCurrent { await settings.refresh() }
            }
        }

    }
    private func spawnSurface(launch: SurfaceLaunchCommand, checkedBrowserBridge: TerminalBrowserBridge?, isRecoveryAttach: Bool) -> Bool {
        terminalPromptObserved = false
        var environment = agentRuntimeEnvironment().environment
        environment = CompactTerminalKind.applyingSpawnMarkers(
            to: environment,
            kind: sessionStore.compactTerminalKind
        )
        var command = launch.command
        var usedBrowserCommand = false
        var browserLaunch = runtime.terminalBrowserLaunchCommands.removeValue(forKey: paneID)
        browserLaunch?.checkingExecutable = false
        if case .localShell = launch, case .local = pane.executionPlan, let bridge = runtime.terminalBrowserSettings?.activeBridge {
            if let browserLaunch, bridge === checkedBrowserBridge, .now < browserLaunch.deadline,
                browserLaunch.rollback == nil || !runtime.isCommandBridgeEnabled
            {
                command = browserLaunch.command
                usedBrowserCommand = true
                environment["PIXEL_SKIP_GRAPHICS_CHECK"] = "1"
            } else if !pane.isBrowser, !runtime.isCommandBridgeEnabled {
                environment["TERMINAL_BROWSER_TERMINAL_SOCKET"] = bridge.socketPath
                // A delayed Device Attributes reply from the probe can land at the source shell prompt.
                environment["PIXEL_SKIP_GRAPHICS_CHECK"] = "1"
            }
        }
        if let browserLaunch, !usedBrowserCommand {
            // The pending launch owns the pane until the timeout rolls it back.
            runtime.terminalBrowserLaunchCommands[paneID] = browserLaunch
            return false
        }
        let createdSurface = runtime.createSurface(
            attachedTo: self,
            workingDirectory: pane.workingDirectory,
            environment: environment,
            command: command
        )
        if let browserLaunch {
            if createdSurface == nil {
                runtime.terminalBrowserLaunchCommands[paneID] = browserLaunch
                if browserLaunch.shouldLaunch != nil { runtime.expireTerminalBrowserLaunch(paneID) }
            } else {
                browserLaunch.completion?.resume(returning: true)
            }
        }

        return completeSurfaceCreation(createdSurface, launch: launch, isRecoveryAttach: isRecoveryAttach)
    }
    private func completeSurfaceCreation(_ createdSurface: ghostty_surface_t?, launch: SurfaceLaunchCommand, isRecoveryAttach: Bool) -> Bool
    {
        // Keep the marker through bridge preflight, then consume it on the
        // first native creation attempt so any retry uses the normal settle.
        runtime.clearInteractiveSplit(paneID)
        if let createdSurface {
            if isRecoveryAttach {
                SessionRecoveryConfirmationCenter.shared.didStartAttach(pane.terminalSessionID)
            }
            commandBridgeEnactor.errorLatched = false
            lifecycleState.nativeSurfaceWasDisposed = false
            lifecycleState.nextMouseSurfaceIncarnationID += 1
            lifecycleState.mouseSurfaceIncarnationID = lifecycleState.nextMouseSurfaceIncarnationID
            terminalEventState.nativeRemotePwdOrigin = (sessionID, pane)
            terminalEventState.nativeRemotePwdSnapshot = (sessionID, pane)
            surface = createdSurface
            awesomux_surface_set_remote_pwd_generation(createdSurface, terminalEventState.nativeRemotePwdGeneration)
            // A VoiceOver accessor firing mid-heal (surface == nil) could have
            // cached an empty read from the OLD surface; don't let it leak
            // into this new surface's first 500ms of life.
            terminalAccessibilityScreenContentsCache.invalidate()
            updateSurfaceDisplayID()
            // Register only while the window is actually visible. The
            // occlusion/attach handlers register it when the window appears.
            if windowIsVisible {
                runtime.noteSurfaceVisibility(paneID: paneID, isVisible: true)
            }
            if !pane.isBrowser { applyPostSpawnPaneState(for: launch) }
        } else if isRecoveryAttach {
            SessionRecoveryConfirmationCenter.shared.cancel(pane.terminalSessionID)
        }
        logSurfaceGeometryDiagnostics(event: "surface-create-after")
        runtime.refreshShellActivity(in: sessionStore)
        sizeDidChange(contentSize)
        needsDisplay = true
        if createdSurface != nil {
            deliverPendingSurfaceKeyEvents()
        } else {
            discardPendingSurfaceKeyEvents()
        }
        return createdSurface != nil
    }

    func agentRuntimeEnvironment() -> AgentRuntimeEnvironment {
        localPermissionPresentationEligible = LocalPermissionPresentation.isEligible(
            executionPlan: pane.executionPlan, compactTerminalKind: sessionStore.compactTerminalKind
        )
        let environment = runtime.agentRuntimeEnvironment(
            sessionID: sessionID,
            paneID: paneID,
            enabledFileDropSources: enabledAgentRuntimeFileDropSources,
            localPermissionsEnabled: localPermissionPresentationEligible,
            localPermissionDescriptorEnabled: pane.executionPlan.remoteTarget == nil,
            localPermissionContext: { [weak store = sessionStore] target in
                guard let store else { return nil }
                return LocalPermissionPresentation.context(for: target, in: store)
            },
            applyEvent: { [weak self] event in
                self?.applyAgentRuntimeEvent(event)
            }
        )
        localPermissionLaunchEnvironment = environment
        return environment
    }

    /// Store-side bookkeeping for a surface that actually spawned. Split from
    /// `finishSurfaceCreation` so the per-launch fork is unit-testable without a
    /// real libghostty surface handle.
    func applyPostSpawnPaneState(for launch: SurfaceLaunchCommand) {
        switch launch {
        case .bridgeAttach:
            guard pane.terminalBackendMetadata.amxAttachDisposition != .existingOnly else {
                return
            }
            if pane.executionPlan.remoteOwnedExecution != nil {
                // Keep carrier reachability separate from established shell
                // metadata: amx cwd here would be the LOCAL ssh client's cwd.
                sessionStore.updateTerminalBackendMetadata(
                    sessionID: sessionID, paneID: paneID, metadata: .amxRemoteCarrier
                )
                commandBridgeEnactor.confirmRemoteOwnedAttach()
                return
            }
            // An armed status feed establishes the session only on `attached`.
            guard commandBridgeEnactor.statusWatcher?.isArmed != true else { return }
            // Legacy attaches have no confirmation feed; retain their spawn marker.
            sessionStore.updateTerminalBackendMetadata(
                sessionID: sessionID,
                paneID: paneID,
                metadata: AmxBackend.establishedSessionMetadata
            )
        case .remoteOwnedAttach:
            // Direct SSH has no local daemon. Clear any saved carrier marker,
            // while preserving the remote session's agent chrome.
            sessionStore.updateTerminalBackendMetadata(
                sessionID: sessionID, paneID: paneID, metadata: .empty
            )
            commandBridgeEnactor.confirmRemoteOwnedAttach()
        case .localShell:
            // Fresh local shell, no bridge reattach: any restored `.waiting`
            // is dead and nothing else clears it (non-bridged panes have no
            // attach hook). No-ops for a genuinely fresh pane.
            sessionStore.resetPaneAgentChromeToShell(sessionID: sessionID, paneID: paneID)
        }
    }

}
