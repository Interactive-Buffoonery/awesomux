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
            let (workspace, pane, resolved) = try store.resolveLocalAPIPane(request, scope: lease.statusScope)
            guard pane.executionPlan == .local else { throw LocalAPIError.unsupportedTarget }

            var target = resolved
            var surfaceView = runtime.cachedSurfaceView(for: pane.id)
            if surfaceView?.surface == nil {
                guard lease.level == .control, runtime.isReady else { throw LocalAPIError.unavailable }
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

            var text: String?
            var truncated: Bool?
            switch operation {
            case .read:
                let incarnation = view.lifecycleState.mouseSurfaceIncarnationID
                let result = await view.recentScrollbackText(surface: surface, maximumBytes: LocalAPIContract.maximumContextBytes)
                guard !Task.isCancelled else { throw LocalAPIError.cancelled }
                let currentLease = try authorization.authorize(request, matching: lease).get()
                guard
                    let (_, _, currentTarget) = try? store.resolveLocalAPIPane(request, scope: currentLease.statusScope, matching: target),
                    runtime.cachedSurfaceView(for: pane.id) === view, view.surface == surface,
                    view.lifecycleState.mouseSurfaceIncarnationID == incarnation
                else { throw LocalAPIError.staleTarget }
                target = currentTarget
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
