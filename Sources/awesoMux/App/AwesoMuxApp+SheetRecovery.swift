import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPIAccess
import DesignSystem
import SwiftUI
import UnicodeHygiene
import UniformTypeIdentifiers
import os
@preconcurrency import UserNotifications

extension AwesoMuxApp {
    /// The presented-mark prevents a wedge heal or an item that never mounted
    /// from replaying a queued managed-SSH offer as though a sheet had closed.
    func handleRequestSheetDismiss() {
        // Every genuine sheet close is also a reconciliation trigger: a wedge
        // that coexisted with a live sheet would otherwise persist until the
        // next activation signal, which a continuous foreground session may
        // never produce.
        scheduleSheetWedgeReconciliation(trigger: "sheetDismiss")
        guard activeSheetDidPresent else { return }
        activeSheetDidPresent = false
        replayQueuedManagedSSHOffer()
    }

    func replayQueuedManagedSSHOffer() {
        guard let session = sessionStore.selectedSession,
            let paneID = session.activePane?.id
        else { return }
        requestManagedSSHWorkspaceOffer(sessionID: session.id, paneID: paneID)
    }

    private var sheetWedgeSnapshot: SheetWedgeRecoveryPolicy.Snapshot {
        let primaryWindow = AwesoMuxWindowRole.primaryContentWindow(
            mainWindow: NSApp.mainWindow,
            keyWindow: NSApp.keyWindow,
            windows: NSApp.windows
        )
        return .init(
            pendingRequestKeys: SheetWedgeRecoveryPolicy.PendingRequests(
                workspaceEdit: workspaceEditRequest != nil,
                paneEdit: paneEditRequest != nil,
                workspaceGroupCreate: workspaceGroupCreateRequest != nil,
                remoteWorkspaceGroupCreate: remoteWorkspaceGroupCreateRequest != nil,
                sshWorkspaceConnect: sshWorkspaceConnectRequest != nil,
                workspaceGroupRename: workspaceGroupRenameRequest != nil,
                projectTranscripts: projectTranscriptBrowserRequest != nil,
                missionControl: missionControlPresented,
                quickSettings: quickSettingsRequest != nil,
                remoteMarkdownPathOpen: remoteMarkdownPathOpenRequest != nil
            ).keys,
            scrollbackDumpPaneIDs: Set(ghosttyRuntime.scrollbackDumpSheetPaneIDsSnapshot),
            hasModalWindow: NSApp.modalWindow != nil,
            primaryWindowSheetAttached: primaryWindow?.attachedSheet != nil,
            anyWindowSheetAttached: NSApp.windows.contains { $0.attachedSheet != nil }
        )
    }

    /// A sheet that never mounts cannot run its dismiss handler, leaving
    /// `isAnySheetPresented` true and workspace commands disabled. Check on
    /// app and window activation, plus wake, which can deliver neither signal.
    /// `scenePhase` alone misses these transitions on macOS.
    ///
    /// Compare pending requests with AppKit after presentation settles. Only
    /// veto recovery at recheck so a modal that closes in the meantime does
    /// not prevent a stale request from clearing.
    func scheduleSheetWedgeReconciliation(trigger: String = "activation") {
        let initial = sheetWedgeSnapshot
        guard !initial.pendingRequestKeys.isEmpty || !initial.scrollbackDumpPaneIDs.isEmpty
        else { return }
        sheetWedgeReconciliationWorkItem?.cancel()
        // Dispatched to the main queue, but the closure is not statically
        // MainActor-isolated — assert it so the contract survives a future
        // refactor, matching the work-item convention elsewhere in the app.
        let workItem = DispatchWorkItem {
            MainActor.assumeIsolated {
                performSheetWedgeHeal(
                    initial: initial,
                    recheck: sheetWedgeSnapshot,
                    trigger: trigger
                )
            }
        }
        sheetWedgeReconciliationWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: workItem)
    }

    /// A keypress on a gated command is unambiguous user intent: heal
    /// synchronously (same snapshot both sides — the stabilization grace is
    /// traded for the certainty that the user is staring at a dead command),
    /// so the very press that found the command dead un-wedges it. Activation
    /// notifications never fire for a keypress in an already-active key
    /// window, which is exactly the reported repro state.
    func healSheetWedgeBeforeGatedCommand() {
        let snapshot = sheetWedgeSnapshot
        performSheetWedgeHeal(initial: snapshot, recheck: snapshot, trigger: "gatedCommand")
    }

    private func performSheetWedgeHeal(
        initial: SheetWedgeRecoveryPolicy.Snapshot,
        recheck: SheetWedgeRecoveryPolicy.Snapshot,
        trigger: String
    ) {
        let keys = SheetWedgeRecoveryPolicy.keysToHeal(initial: initial, recheck: recheck)
        guard !keys.isEmpty else { return }
        // Unconditional logger, not ShortcutDiagnostics: a wedge heal is rare,
        // carries only fixed keys/booleans/counts, and is most needed in
        // shipped builds where the diagnostics env var is never set.
        Self.sheetWedgeLogger.notice(
            "sheetWedgeHeal trigger=\(trigger, privacy: .public) keys=\(keys.sorted().joined(separator: ","), privacy: .public) modalWindow=\(recheck.hasModalWindow, privacy: .public) primarySheet=\(recheck.primaryWindowSheetAttached, privacy: .public) anySheet=\(recheck.anyWindowSheetAttached, privacy: .public) selectedSession=\(sessionStore.selectedSessionID != nil, privacy: .public) scrollbackPanes=\(recheck.scrollbackDumpPaneIDs.count, privacy: .public)"
        )
        healWedgedSheetRequests(
            keys,
            scrollbackPaneIDs: SheetWedgeRecoveryPolicy.scrollbackPaneIDsToHeal(
                initial: initial,
                recheck: recheck
            )
        )
        // An offer that arrived while the wedge gated its setter was never
        // consumed, and nothing else re-triggers it (the pane's task ID is
        // unchanged and the presented-mark suppresses the dismiss replay).
        // Replay on the next turn, once the cleared state has settled.
        DispatchQueue.main.async {
            replayQueuedManagedSSHOffer()
        }
    }

    private func healWedgedSheetRequests(
        _ keys: Set<String>,
        scrollbackPaneIDs: Set<TerminalPane.ID>
    ) {
        // Healing sshWorkspaceConnect discards an already-consumed managed-SSH offer:
        // the setter consumed it before the sheet failed to mount. This loss is logged;
        // re-parking the offer needs store support that does not exist yet.
        typealias Key = SheetWedgeRecoveryPolicy.RequestKey
        if keys.contains(Key.workspaceEdit) { workspaceEditRequest = nil }
        if keys.contains(Key.paneEdit) { paneEditRequest = nil }
        if keys.contains(Key.workspaceGroupCreate) { workspaceGroupCreateRequest = nil }
        if keys.contains(Key.remoteWorkspaceGroupCreate) { remoteWorkspaceGroupCreateRequest = nil }
        if keys.contains(Key.sshWorkspaceConnect) { sshWorkspaceConnectRequest = nil }
        if keys.contains(Key.workspaceGroupRename) { workspaceGroupRenameRequest = nil }
        if keys.contains(Key.projectTranscripts) { projectTranscriptBrowserRequest = nil }
        if keys.contains(Key.missionControl) { missionControlPresented = false }
        if keys.contains(Key.quickSettings) { quickSettingsRequest = nil }
        if keys.contains(Key.remoteMarkdownPathOpen) { remoteMarkdownPathOpenRequest = nil }
        healScrollbackDumps(scrollbackPaneIDs)
    }

    private func healScrollbackDumps(_ scrollbackPaneIDs: Set<TerminalPane.ID>) {
        for paneID in scrollbackPaneIDs {
            ghosttyRuntime.healScrollbackDumpSheetFlag(for: paneID)
        }
    }
}
