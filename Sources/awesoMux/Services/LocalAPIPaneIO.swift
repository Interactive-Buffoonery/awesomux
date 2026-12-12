import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxLocalAPI
import Carbon.HIToolbox
import Foundation
import GhosttyKit

extension LocalAPIService {
    static func paneIOResponse(
        _ request: LocalAPIRequest,
        operation: LocalAPIOperation,
        instance: UUID,
        lease: LocalAPIAuthorizationLease,
        authorization: LocalAPIAuthorizationProvider,
        store: SessionStore,
        runtime: GhosttyRuntime
    ) async -> LocalAPIResponse {
        do {
            guard !Task.isCancelled else { throw LocalAPIError.cancelled }
            _ = try authorization.authorize(request, matching: lease).get()
            guard operation == .read || lease.level == .control else { throw LocalAPIError.permissionDenied }
            let keyEvent = try request.key.map(terminalKeyEvent)
            let mounted = try paneIOSurface(request, lease: lease, store: store, runtime: runtime)
            let view = mounted.view
            let surface = mounted.surface
            var target = mounted.target

            var text: String?
            var truncated: Bool?
            switch operation {
            case .read:
                let result = await view.recentScrollbackText(surface: surface, maximumBytes: LocalAPIContract.maximumContextBytes)
                guard !Task.isCancelled else { throw LocalAPIError.cancelled }
                let currentLease = try authorization.authorize(request, matching: lease).get()
                target = try mounted.revalidate(request, scope: currentLease.statusScope, store: store, runtime: runtime)
                switch result {
                case .loaded(let contents):
                    (text, truncated) = (contents, false)
                case .recent(let contents):
                    (text, truncated) = (contents, true)
                case .tooLarge: throw LocalAPIError.contextTooLarge
                case .busy, .failed: throw LocalAPIError.unavailable
                }
            case .paste:
                guard let contents = request.text else { throw LocalAPIError.invalidRequest }
                guard !view.inputState.surfaceInputDiscarded, view.sendText(contents) else { throw LocalAPIError.unavailable }
            case .key:
                guard var event = keyEvent else { throw LocalAPIError.invalidRequest }
                guard !ghostty_surface_key_is_binding(surface, event, nil) else { throw LocalAPIError.permissionDenied }
                guard !view.inputState.surfaceInputDiscarded else { throw LocalAPIError.unavailable }
                let submits = event.keycode == kVK_Return && view.isShellPane
                view.prepareShellActivityCommandSubmit(shouldRefreshShellActivity: submits)
                let handled = ghostty_surface_key(surface, event)
                event.action = GHOSTTY_ACTION_RELEASE
                event.mods = GHOSTTY_MODS_NONE
                _ = ghostty_surface_key(surface, event)
                if handled { view.markNeedsAttentionPromptAnswered() }
                view.scheduleShellActivityRefreshIfCommandSubmitted(handled: handled, shouldRefreshShellActivity: submits)
            default:
                throw LocalAPIError.unsupportedOperation
            }
            return LocalAPIResponse(
                requestID: request.requestID, profile: request.profile, appInstanceID: instance, capturedAt: Date(),
                pane: target, text: text, truncated: truncated
            )
        } catch {
            return LocalAPIResponse(requestID: request.requestID, error: error as? LocalAPIError ?? .transportFailure)
        }
    }

    static func prepareWatch(
        _ request: LocalAPIRequest, lease: LocalAPIAuthorizationLease, authorization: LocalAPIAuthorizationProvider,
        store: SessionStore, runtime: GhosttyRuntime, deadline: ContinuousClock.Instant
    ) async throws -> LocalAPIWatchTarget {
        guard ContinuousClock.now < deadline else { throw LocalAPIError.timeout }
        _ = try authorization.authorize(request, matching: lease).get()
        let mounted = try paneIOSurface(request, lease: lease, store: store, runtime: runtime, requiresBridge: true)
        let view = mounted.view
        let sessionID = mounted.terminalSessionID
        guard view.commandBridgeSessionID == sessionID else { throw LocalAPIError.commandBridgeRequired }
        let attachTargetChange = await view.commandBridgeEnactor.waitForDaemonAttach()
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw LocalAPIError.timeout }
        _ = try authorization.authorize(request, matching: lease).get()
        // The request version was checked before surface creation. Only the Control
        // watch that started this surface may follow its exact startup transition.
        let startupTarget =
            mounted.startedSurface && attachTargetChange?.before.targetVersion == mounted.target.targetVersion
            ? attachTargetChange?.after : nil
        let target = try mounted.revalidate(request, scope: lease.statusScope, store: store, runtime: runtime, matching: startupTarget)
        guard runtime.isCommandBridgeEnabled else { throw LocalAPIError.commandBridgeRequired }
        guard view.commandBridgeSessionID == sessionID, !view.commandBridgeErrorLatched else { throw LocalAPIError.staleTarget }
        guard let daemon = view.commandBridgeEnactor.respawnLedger.lastIncarnation else { throw LocalAPIError.unavailable }
        guard let pid = Int32(exactly: daemon.pid), ProcessLivenessProbe.matchesDaemonIncarnation(daemon) else {
            throw LocalAPIError.staleTarget
        }
        let size = ghostty_surface_size(mounted.surface)
        let watchID = UUID()
        return LocalAPIWatchTarget(
            pane: target, socketPath: AmxBackend.sessionSocketDirectory() + "/" + sessionID.rawValue,
            daemonPID: pid, daemonCreatedAt: daemon.createdAt,
            rows: (1...4096).contains(size.rows) ? size.rows : 24, columns: (1...4096).contains(size.columns) ? size.columns : 80,
            readWatchKey: { AmxWatchKey.read() },
            setRelayActive: { [weak view] active in view?.commandBridgeEnactor.setLocalAPIWatch(watchID, active: active) }
        ) { [weak store, weak runtime] in
            guard let store, let runtime else { throw LocalAPIError.appUnavailable }
            _ = try mounted.revalidate(request, scope: lease.statusScope, store: store, runtime: runtime, matching: target)
            guard runtime.isCommandBridgeEnabled, view.commandBridgeSessionID == sessionID,
                !view.commandBridgeErrorLatched, view.commandBridgeEnactor.respawnLedger.lastIncarnation == daemon
            else { throw LocalAPIError.staleTarget }
        }
    }

    @MainActor
    private struct PaneIOSurface {
        let target: LocalAPIPane
        let view: GhosttySurfaceNSView
        let surface: ghostty_surface_t
        let incarnation: UInt64?
        let terminalSessionID: TerminalSessionID
        let startedSurface: Bool

        func revalidate(
            _ request: LocalAPIRequest, scope: LocalAPITargetScope, store: SessionStore, runtime: GhosttyRuntime,
            matching expected: LocalAPIPane? = nil
        ) throws -> LocalAPIPane {
            let expected = expected ?? target
            guard expected.paneID == target.paneID, expected.workspaceID == target.workspaceID,
                let (_, pane, current) = try? store.resolveLocalAPIPane(request, scope: scope, matching: expected),
                pane.terminalSessionID == terminalSessionID, view.pane.terminalSessionID == terminalSessionID,
                pane.executionPlan == .local, view.pane.executionPlan == .local,
                runtime.cachedSurfaceView(for: target.paneID) === view, view.surface == surface,
                view.lifecycleState.mouseSurfaceIncarnationID == incarnation
            else { throw LocalAPIError.staleTarget }
            return current
        }
    }

    private static func paneIOSurface(
        _ request: LocalAPIRequest, lease: LocalAPIAuthorizationLease, store: SessionStore, runtime: GhosttyRuntime,
        requiresBridge: Bool = false
    ) throws -> PaneIOSurface {
        guard !Task.isCancelled else { throw LocalAPIError.cancelled }
        let (workspace, pane, resolved) = try store.resolveLocalAPIPane(request, scope: lease.statusScope)
        guard pane.executionPlan == .local else { throw LocalAPIError.unsupportedTarget }
        guard !requiresBridge || runtime.isCommandBridgeEnabled else { throw LocalAPIError.commandBridgeRequired }

        var target = resolved
        var surfaceView = runtime.cachedSurfaceView(for: pane.id)
        let startedSurface = surfaceView?.surface == nil
        if startedSurface {
            guard lease.level == .control, runtime.isReady else { throw LocalAPIError.unavailable }
            if requiresBridge, AmxBackend.bundledExecutableURL() == nil { throw LocalAPIError.unavailable }
            let integrations = runtime.agentIntegrations
            let created = runtime.surfaceView(
                sessionStore: store, session: workspace, pane: pane,
                enabledAgentRuntimeFileDropSources: AgentRuntimeConsent.enabledFileDropSources(from: integrations),
                grokIconEnabled: integrations.grok.enabled
            )
            created.createSurfaceIfNeeded()
            if !created.terminalIsFocused, let surface = created.surface {
                ghostty_surface_set_focus(surface, false)
            }
            surfaceView = created
            // Starting a fresh shell can clear the restored agent identity.
            guard let currentPane = store.session(id: workspace.id)?.layout.pane(id: pane.id) else {
                throw LocalAPIError.staleTarget
            }
            target = try store.localAPIPane(currentPane, workspaceID: workspace.id)
        }
        guard let view = surfaceView, let surface = view.surface else { throw LocalAPIError.unavailable }
        guard view.pane.terminalSessionID == pane.terminalSessionID, view.pane.executionPlan == pane.executionPlan else {
            throw LocalAPIError.staleTarget
        }
        guard !Task.isCancelled else { throw LocalAPIError.cancelled }
        return PaneIOSurface(
            target: target, view: view, surface: surface, incarnation: view.lifecycleState.mouseSurfaceIncarnationID,
            terminalSessionID: pane.terminalSessionID, startedSurface: startedSurface
        )
    }

    private static func terminalKeyEvent(_ name: String) throws -> ghostty_input_key_s {
        var event = ghostty_input_key_s()
        event.action = GHOSTTY_ACTION_PRESS
        let keycode: Int
        switch name.lowercased() {
        case "enter": keycode = kVK_Return
        case "tab": keycode = kVK_Tab
        case "escape": keycode = kVK_Escape
        case "up": keycode = kVK_UpArrow
        case "down": keycode = kVK_DownArrow
        case "left": keycode = kVK_LeftArrow
        case "right": keycode = kVK_RightArrow
        case "backspace": keycode = kVK_Delete
        case "ctrl-c":
            keycode = kVK_ANSI_C
            event.mods = GHOSTTY_MODS_CTRL
            event.unshifted_codepoint = 0x63
        case "ctrl-d":
            keycode = kVK_ANSI_D
            event.mods = GHOSTTY_MODS_CTRL
            event.unshifted_codepoint = 0x64
        default:
            throw LocalAPIError.invalidRequest
        }
        event.keycode = UInt32(keycode)
        return event
    }
}
