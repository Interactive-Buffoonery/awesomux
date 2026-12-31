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
    func discardSurface(for paneID: TerminalPane.ID, preservingRestartNotice: Bool = false) {
        cancelBrowserLaunch(for: paneID)
        clearInteractiveSplit(paneID)
        if !preservingRestartNotice {
            clearSessionRestartNotice(for: paneID, afterLayout: true)
        }
        cancelCommandRetry(toPane: paneID)
        // Stop a closed pane's submit/finish ladder from waking up to re-sample
        // a surface set it no longer belongs to. Done before the surface-view
        // guard so a redundant discard (surface already gone, ladder still
        // in-flight) still cancels the orphaned task.
        shellActivityLifecycleRefreshTasks.removeValue(forKey: paneID)?.cancel()
        lastRemoteLivenessSchedule[paneID] = nil
        if let workspaceID = surfaceViews[paneID]?.sessionID {
            Task {
                await remoteLivenessPoller.cancel(
                    workspaceID: workspaceID,
                    paneID: paneID
                )
            }
        }
        noteSurfaceVisibility(paneID: paneID, isVisible: false)
        secureInputCoordinator.removePane(paneID)
        guard let surfaceView = removeCachedSurface(for: paneID) else {
            #if DEBUG
                logSurfaceCacheEvent("discard-miss", paneID: paneID)
            #endif
            return
        }

        // Resolve the recovery-record key from the linked record, the active bridge
        // session, or — when neither is set yet — the pane's own terminalSessionID.
        // That last fallback covers a healed pane re-foregrounded but not yet
        // re-attached: its fresh view's `commandBridgeSessionID` is still nil, so a
        // genuine close in that pre-attach window would otherwise leave the record
        // (preserved by the earlier heal) orphaned. The pane always carries its
        // terminalSessionID, so the key is always recoverable.
        let recoverySessionID =
            surfaceView.commandBridgeRecoveryRecord?.terminalSessionID
            ?? surfaceView.commandBridgeSessionID
            ?? surfaceView.pane.terminalSessionID
        let preservesRecoveryRecord = surfaceView.ignoresProcessExitAfterCommandBridgeHeal

        localPermissionCoordinator.retire(paneID: paneID)
        agentRuntimeEventBridge.stopWatching(paneID: paneID)
        surfaceView.disposeNativeSurface()
        surfaceView.removeFromSuperview()
        // The heal sets `ignoresProcessExitAfterCommandBridgeHeal` to keep the record
        // alive across the view swap; every other discard is a genuine teardown, so
        // free the record (no-op when the pane never had one).
        if BridgeGenerationRegistry.shouldTearDown(preservesRecoveryRecord: preservesRecoveryRecord) {
            discardCommandBridgeRecoveryRecord(for: recoverySessionID)
            // Genuine close also drops the session's long-lived attach preflight —
            // a heal keeps it so the successor's re-mint can break the previous
            // generation through its retained listener handle.
            retireBridgeAttachPreflightAndGeneration(for: recoverySessionID)
            // Genuine close: break this session's live bridge generation now
            // (cancel the reverse forward, rm the remote socket by exact ledger
            // path, shut the listener). The heal branch deliberately does none of
            // this — the generation is transferred, and the attach sequence breaks
            // the old one only after the successor publishes (the recovery-record
            // survival contract). Fire-and-forget: teardown is async best-effort
            // and must not block the discard, which runs during AppKit layout.
        }
        #if DEBUG
            logSurfaceCacheEvent("discard", paneID: paneID)
        #endif
    }

    func discardSurfaces(for session: TerminalSession) {
        #if DEBUG
            logSurfaceCacheEvent(
                "discard-session-start",
                sessionID: session.id,
                paneID: session.activePaneID
            )
        #endif
        // Tear down each pane's surface, then free its command-bridge recovery
        // record. A daemon-death heal that bailed before remount (pane unmounted,
        // no container) preserves the record but evicts the surface, so the
        // per-pane `discardSurface` can't reach it (cache-miss → early return). The
        // session is closing here, so drop every pane's record directly by
        // terminalSessionID — otherwise it leaks for the app's lifetime.
        //
        // Also tear down bridge preflight/registry on cache-miss: without this,
        // a healed-but-unmounted workspace close left reverse-forwards and
        // listeners live until app quit.
        for pane in session.panes {
            discardSurface(for: pane.id)
            discardCommandBridgeRecoveryRecord(for: pane.terminalSessionID)
            retireBridgeAttachPreflightAndGeneration(for: pane.terminalSessionID)
        }
        #if DEBUG
            logSurfaceCacheEvent(
                "discard-session-finish",
                sessionID: session.id,
                paneID: session.activePaneID
            )
        #endif
    }

    func discardAllSurfaces() {
        cancelAllBrowserLaunches()
        interactiveSplitSources.removeAll()
        for task in commandRetryTasks.values { task.cancel() }
        commandRetryTasks.removeAll()
        #if DEBUG
            logSurfaceCacheEvent("discard-all-start")
        #endif
        localPermissionCoordinator.retireAll()
        agentRuntimeEventBridge.stopWatchingAll()
        for task in shellActivityLifecycleRefreshTasks.values {
            task.cancel()
        }
        shellActivityLifecycleRefreshTasks.removeAll()
        visibleSurfaceSamplingPaneIDs.removeAll()
        stopVisibleSurfaceSamplingIfIdle()
        secureInputCoordinator.reset()
        for surfaceView in surfaceViews.values {
            RemoteMarkdownFetchProgressCoordinator.shared.unregisterSurface(surfaceView)
            surfaceView.disposeNativeSurface()
            surfaceView.removeFromSuperview()
        }

        clearSurfaceCache()
        #if DEBUG
            logSurfaceCacheEvent("discard-all-finish")
        #endif
    }

    /// True while no pane has spawned its native surface yet — the cold-launch
    /// window where the terminal-detail pane is still being laid out from a
    /// placeholder width toward its settled size. Every such pane (a restored
    /// split mounts several at once, before any has a surface) defers spawn until
    /// its width settles. Once any surface exists the layout is settled, so
    /// user-created panes spawn immediately at their real width.
    func isColdStartSurfacePhase() -> Bool {
        !surfaceViews.values.contains(where: \.hasNativeSurface)
    }

    func discardSurfacesNotIn(_ retainedPaneIDs: Set<TerminalPane.ID>) {
        let stalePaneIDs = Set(surfaceViews.keys).union(commandRetryTasks.keys).union(restartedSessionNotices.keys)
            .union(interactiveSplitSources.keys).subtracting(
                retainedPaneIDs)
        guard !stalePaneIDs.isEmpty else {
            return
        }

        #if DEBUG
            logSurfaceCacheEvent("discard-stale-start")
        #endif
        for paneID in stalePaneIDs {
            discardSurface(for: paneID)
        }
        #if DEBUG
            logSurfaceCacheEvent("discard-stale-finish")
        #endif
    }
}
