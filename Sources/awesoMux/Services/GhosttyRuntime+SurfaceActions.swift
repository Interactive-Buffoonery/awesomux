import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPI
import Carbon.HIToolbox
import Darwin
import DesignSystem
import Foundation
import GhosttyKit
import Observation
import SwiftUI
import os

extension GhosttyRuntime {
    /// Dismissible runtime chrome; never restore a notice from a prior app launch.
    enum RestartKind { case freshShell, unmanaged }

    struct SessionRestartNotice: Equatable {
        let kind: RestartKind
        private let id = UUID()
    }

    func clearSessionRestartNotice(for paneID: TerminalPane.ID, afterLayout: Bool = false) {
        guard let noticeID = restartedSessionNotices[paneID] else { return }
        if afterLayout {
            // A delayed cleanup must not erase a newer attach outcome.
            DispatchQueue.main.async { [weak self] in
                guard self?.restartedSessionNotices[paneID] == noticeID else { return }
                self?.clearSessionRestartNotice(for: paneID)
            }
        } else {
            restartedSessionNotices.removeValue(forKey: paneID)
        }
    }

    func queueTerminalBrowserLaunch(
        paneID: TerminalPane.ID, command: String, deadline: ContinuousClock.Instant,
        completion: CheckedContinuation<Bool, Never>? = nil, shouldLaunch: (() -> Bool)? = nil, rollback: (() -> Void)? = nil
    ) {
        terminalBrowserLaunchCommands[paneID] = .init(
            command: command, deadline: deadline, completion: completion, shouldLaunch: shouldLaunch, rollback: rollback)
        // An explicit link can replace an exited surface before SwiftUI sees it stop.
        markBrowserPaneMounted(paneID, needsRemount: shouldLaunch != nil)
        Task { @MainActor [weak self] in
            try? await ContinuousClock().sleep(until: deadline, tolerance: .zero)
            guard self?.terminalBrowserLaunchCommands[paneID]?.deadline == deadline else { return }
            self?.expireTerminalBrowserLaunch(paneID)
        }
    }

    struct TerminalBrowserLaunch {
        let command: String
        let deadline: ContinuousClock.Instant
        let completion: CheckedContinuation<Bool, Never>?
        let shouldLaunch: (() -> Bool)?
        let rollback: (() -> Void)?
        var checkingExecutable = false
    }

    func expireTerminalBrowserLaunch(_ paneID: TerminalPane.ID) {
        guard let launch = terminalBrowserLaunchCommands.removeValue(forKey: paneID) else { return }
        discardSurface(for: paneID)
        launch.rollback?()
        launch.completion?.resume(returning: false)
    }

    func surfaceView(
        sessionStore: SessionStore,
        session: TerminalSession,
        pane: TerminalPane,
        enabledAgentRuntimeFileDropSources: Set<AgentRuntimeSource>,
        grokIconEnabled: Bool
    ) -> GhosttySurfaceNSView {
        if let surfaceView = surfaceViews[pane.id] {
            surfaceView.update(
                sessionStore: sessionStore,
                session: session,
                pane: pane,
                enabledAgentRuntimeFileDropSources: enabledAgentRuntimeFileDropSources,
                grokIconEnabled: grokIconEnabled
            )
            // Intentionally not logged: this fires on every SwiftUI re-render
            // (resize, focus shift, state churn) and floods the unified-log
            // ring buffer. Cache lifecycle is captured by create/discard.
            return surfaceView
        }

        #if DEBUG
            logSurfaceCacheEvent("create-start", sessionID: session.id, paneID: pane.id)
        #endif
        let surfaceView = GhosttySurfaceNSView(
            runtime: self,
            sessionStore: sessionStore,
            session: session,
            pane: pane,
            enabledAgentRuntimeFileDropSources: enabledAgentRuntimeFileDropSources,
            grokIconEnabled: grokIconEnabled
        )
        cacheSurface(surfaceView, for: pane.id)
        #if DEBUG
            logSurfaceCacheEvent("create-finish", sessionID: session.id, paneID: pane.id)
        #endif
        return surfaceView
    }

    func noteInteractiveSplit(_ paneID: TerminalPane.ID, from sourcePaneID: TerminalPane.ID) {
        // Repeated splits can target a sibling that is still waiting to spawn.
        let liveSourceID = interactiveSplitSources[sourcePaneID] ?? sourcePaneID
        guard let source = surfaceViews[liveSourceID], source.hasNativeSurface, source.windowIsVisible else { return }
        interactiveSplitSources[paneID] = liveSourceID
    }

    func isInteractiveSplit(_ pane: GhosttySurfaceNSView, in window: NSWindow) -> Bool {
        guard let sourceID = interactiveSplitSources[pane.paneID],
            let source = surfaceViews[sourceID]
        else { return false }
        return source.hasNativeSurface && source.window === window && source.sessionID == pane.sessionID
    }

    func clearInteractiveSplit(_ paneID: TerminalPane.ID) {
        interactiveSplitSources.removeValue(forKey: paneID)
    }

    func cachedSurfaceView(for paneID: TerminalPane.ID) -> GhosttySurfaceNSView? {
        surfaceViews[paneID]
    }

    @discardableResult
    func presentSearch(in paneID: TerminalPane.ID) -> Bool {
        guard !isScrollbackDumpSheetPresented,
            let surfaceView = surfaceViews[paneID]
        else {
            return false
        }
        surfaceView.presentSearch()
        return true
    }

    /// Drive a manual remote reconnect on the pane's surface view (INT-697).
    /// The view survives the error latch (`disposeNativeSurface` doesn't evict
    /// it; only `discardSurface` does), so the lookup succeeds for a latched
    /// pane. Returns false when no surface view is registered.
    @discardableResult
    func reconnectRemotePane(in paneID: TerminalPane.ID) -> Bool {
        guard let surfaceView = surfaceViews[paneID] else {
            return false
        }
        surfaceView.reconnectRemotePane()
        return true
    }

    @discardableResult
    func presentScrollbackDump(in paneID: TerminalPane.ID) -> Bool {
        guard !isScrollbackDumpSheetPresented,
            let surfaceView = surfaceViews[paneID]
        else {
            return false
        }
        surfaceView.presentScrollbackDump()
        return true
    }

    /// Sheet-wedge heal (issue #202): the dump flag is raised at request time,
    /// so a sheet that never mounts leaves it latched — which disables the
    /// find/scrollback command surface app-wide AND blocks `presentSearch`'s
    /// own guard. Per-pane so a heal never touches a sibling pane's live dump;
    /// dismiss through the surface view when one exists so flag and sheet
    /// state stay coherent.
    func healScrollbackDumpSheetFlag(for paneID: TerminalPane.ID) {
        if let surfaceView = surfaceViews[paneID] {
            surfaceView.dismissScrollbackDump()
        } else {
            setScrollbackDumpSheetPresented(false, for: paneID)
        }
    }

    /// Types chrome-originated text (e.g. the Path Bar's ⌥-checkout or the document
    /// nudge) into a pane's surface as if the user had typed it.
    ///
    /// Returns `true` when the pane has a live surface and the text was staged;
    /// `false` when no surface exists for `paneID` (process exited, pane not yet
    /// spawned). The nudge button uses the return value to disable itself rather than
    /// silently no-op when the target terminal's process has died.
    @discardableResult
    func sendText(
        _ text: String,
        toPane paneID: TerminalPane.ID,
        focusingSurface: Bool = true
    ) -> Bool {
        guard let surface = surfaceViews[paneID], !surface.pane.isBrowser, surface.hasNativeSurface else { return false }
        if focusingSurface {
            return surface.writeFromChrome(text)
        } else {
            return surface.sendText(text)
        }
    }

    @discardableResult
    func scheduleCommandRetry(toPane paneID: TerminalPane.ID, action: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        cancelCommandRetry(toPane: paneID)
        let clock = commandRetryClock
        let task = Task { @MainActor [weak self] in
            do { try await clock.sleep(for: .milliseconds(80)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.commandRetryTasks[paneID] = nil
            action()
        }
        commandRetryTasks[paneID] = task
        return task
    }

    func cancelCommandRetry(toPane paneID: TerminalPane.ID) {
        commandRetryTasks.removeValue(forKey: paneID)?.cancel()
    }

    /// Queued commands submit separately: surface text is a bracketed paste,
    /// so a newline inside it does not press Return at an interactive prompt.
    @discardableResult
    func submitCommand(_ command: String, toPane paneID: TerminalPane.ID) -> Bool {
        guard let surface = surfaceViews[paneID], !surface.pane.isBrowser, surface.hasNativeSurface else { return false }
        let refreshShellActivity = surface.isShellPane
        guard surface.sendText(command) else { return false }
        surface.prepareShellActivityCommandSubmit(shouldRefreshShellActivity: refreshShellActivity)
        let accepted = surface.performBindingAction("text:\\r")
        surface.scheduleShellActivityRefreshIfCommandSubmitted(
            handled: accepted, shouldRefreshShellActivity: refreshShellActivity
        )
        return accepted
    }

    /// Restores first responder to a pane's live surface. Used when a chrome
    /// sheet (the rich-input composer) dismisses, so keyboard/VoiceOver focus
    /// lands on the terminal the composed text targets rather than being
    /// stranded. No-ops when the surface is gone.
    func focusSurface(toPane paneID: TerminalPane.ID) {
        guard let surface = surfaceViews[paneID] else { return }
        if surface.window?.makeFirstResponder(surface) == true {
            surface.setAccessibilityFocused(true)
        }
    }
}
extension GhosttyRuntime {
    enum DesktopNotificationEffect: Equatable {
        case ignore
        case markNeedsAttention
    }

    nonisolated static func secureInputMode(
        _ mode: ghostty_action_secure_input_e
    ) -> SecureInputCoordinator.Mode? {
        switch mode {
        case GHOSTTY_SECURE_INPUT_ON:
            return .enabled
        case GHOSTTY_SECURE_INPUT_OFF:
            return .off
        case GHOSTTY_SECURE_INPUT_TOGGLE:
            return .toggle
        default:
            return nil
        }
    }

    /// Determines the side effect for a desktop notification.
    ///
    /// The title and body are accepted but intentionally not parsed. Keeping the
    /// payload in this decision point makes callback changes confront the rule:
    /// OSC notifications are output-attention signals, not agent runtime events.
    nonisolated static func desktopNotificationEffect(
        title _: String,
        body _: String,
        outputMarksAttention: Bool
    ) -> DesktopNotificationEffect {
        outputMarksAttention ? .markNeedsAttention : .ignore
    }

}
