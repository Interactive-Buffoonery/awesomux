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
    /// Samples every cached surface once (libghostty FFI reads +
    /// `ProcessLivenessProbe` libproc calls per surface — see INT-185
    /// measurement notes on `refreshTerminalQuitConfirmationRisks`). Exposed
    /// so a caller juggling several `SessionStore`s (the quit path: main +
    /// every floating slot + the pop-up store) can sample ONCE and apply the
    /// same snapshot list to each store, instead of each store triggering
    /// its own full re-sample of this same shared dictionary.
    func currentTerminalQuitConfirmationSnapshots() -> [TerminalQuitConfirmationSnapshot] {
        surfaceViews.values.map { surfaceView in
            let (liveness, sampledComm) = surfaceView.terminalQuitConfirmationLivenessAndComm()
            let needsConfirmation = surfaceView.promptMarkerIsAwayFromPrompt() ?? false
            return TerminalQuitConfirmationSnapshot(
                sessionID: surfaceView.sessionID,
                paneID: surfaceView.paneID,
                needsConfirmation: needsConfirmation,
                promptObserved: surfaceView.terminalPromptObserved,
                liveness: liveness,
                sampledComm: sampledComm
            )
        }
    }

    /// INT-185: measured at ~17-75µs/surface depending on probe shape (idle
    /// shell cheapest, bridged daemon tree heaviest — see the benchmark
    /// suite). This single-store convenience is for standalone callers; a
    /// caller juggling several `SessionStore`s at once (the quit path:
    /// main + every floating slot + the pop-up store) should call
    /// `currentTerminalQuitConfirmationSnapshots()` ONCE itself and fan the
    /// same list out via `updateTerminalQuitConfirmationRisks`/
    /// `TerminalPanelController.applyTerminalQuitConfirmationSnapshots(_:)`
    /// instead of each store triggering its own full resample — see
    /// `AppDelegate.applicationShouldTerminate`, which used to pay for
    /// main + floating-slot-count + pop-up full resamples of this same
    /// dictionary per quit, unbounded in floating-slot count.
    ///
    /// Reuse is not just "safe," it's equivalent: this whole scan runs
    /// synchronously on the main thread with no `await` between the old
    /// per-store calls, so nothing else could run and mutate `surfaceViews`
    /// between them anyway. Re-probing per store bought no real freshness —
    /// microseconds of syscall-observable drift either way — only redundant
    /// syscalls. `updateTerminalQuitConfirmationRisks` maps by paneID and
    /// ignores entries a given store doesn't own, so handing the SAME
    /// snapshot list to multiple stores is safe.
    func refreshTerminalQuitConfirmationRisks(in sessionStore: SessionStore) {
        let snapshots = currentTerminalQuitConfirmationSnapshots()
        let sampledPaneIDs = Set(snapshots.lazy.filter { $0.liveness != .unsampled }.map(\.paneID))
        var unattachedTabs: [TerminalQuitConfirmationSnapshot] = []
        for session in sessionStore.groups.flatMap(\.sessions) {
            guard let group = session.layout.firstDocumentGroup else { continue }
            for pane in group.entries.compactMap(\.terminal) {
                guard !sampledPaneIDs.contains(pane.id),
                    pane.localTerminalSessionName != nil,
                    !AmxBackend.sessionSocketIsMissing(pane.terminalSessionID)
                else { continue }
                // Restored tabs can have a daemon before their surface attaches.
                // Keep destructive close guarded until the process can be sampled.
                unattachedTabs.append(
                    TerminalQuitConfirmationSnapshot(
                        sessionID: session.id, paneID: pane.id,
                        needsConfirmation: false, promptObserved: false, liveness: .bridgedIndeterminate
                    )
                )
            }
        }
        let unattachedPaneIDs = Set(unattachedTabs.map(\.paneID))
        sessionStore.updateTerminalQuitConfirmationRisks(
            snapshots.filter { !unattachedPaneIDs.contains($0.paneID) } + unattachedTabs
        )
    }

    /// One sampler tick sweeps EVERY cached surface (mirrors
    /// `refreshShellActivity`): a stale agent glyph is most visible on a
    /// background session's sidebar tile, whose own detached view isn't
    /// sampling. Each view applies the reset through its own session store,
    /// so floating-panel panes are covered too. Each view gates its libproc
    /// probe to agent-tagged panes, managed-SSH observations, observed agent
    /// activity, or an untagged shell that currently has a foreground command
    /// running (so first-time agent recognition by process name still works);
    /// idle plain shells stop after cheap libghostty reads.
    func detectExitedAgents() {
        for surfaceView in surfaceViews.values {
            surfaceView.detectAgentExitedToShell()
        }
    }

    func refreshShellActivity(in sessionStore: SessionStore) {
        applyShellActivitySnapshots(currentShellActivitySnapshots(), in: sessionStore)
    }

    func currentShellActivitySnapshots() -> [ShellActivitySnapshot] {
        surfaceViews.values.compactMap { $0.shellActivitySnapshot() }
    }

    func applyShellActivitySnapshots(_ snapshots: [ShellActivitySnapshot], in sessionStore: SessionStore) {
        let hasPendingDebounce = sessionStore.updateShellActivity(snapshots)
        scheduleShellActivityDebounceRefreshIfNeeded(
            hasPendingDebounce,
            sessionStore: sessionStore
        )
    }

    /// Silent shell commands can flip the prompt marker after Return has been
    /// accepted without producing another draw, so one post-submit sample can
    /// miss the active window entirely.
    static let shellActivityCommandSubmitRefreshDelays: [TimeInterval] = [
        0.05,
        0.15,
        0.30,
        0.50,
        0.80,
    ]

    static let commandFinishedRefreshDelays: [TimeInterval] = [
        0.05,
        0.15,
        0.30,
    ]

    func scheduleShellActivityRefreshAfterCommandSubmit(
        for paneID: TerminalPane.ID,
        in sessionStore: SessionStore
    ) {
        scheduleShellActivityLifecycleRefresh(
            for: paneID,
            in: sessionStore,
            delays: Self.shellActivityCommandSubmitRefreshDelays
        )
    }

    func scheduleShellActivityRefreshAfterCommandFinished(
        for paneID: TerminalPane.ID,
        in sessionStore: SessionStore
    ) {
        scheduleShellActivityLifecycleRefresh(
            for: paneID,
            in: sessionStore,
            delays: Self.commandFinishedRefreshDelays
        )
    }

    private func scheduleShellActivityLifecycleRefresh(
        for paneID: TerminalPane.ID,
        in sessionStore: SessionStore,
        delays: [TimeInterval]
    ) {
        // Cancel only THIS pane's prior ladder, not every pane's.
        shellActivityLifecycleRefreshTasks[paneID]?.cancel()
        shellActivityLifecycleRefreshTasks[paneID] = Task {
            @MainActor [weak self, weak sessionStore] in
            var elapsed: TimeInterval = 0
            for delay in delays {
                let sleepDelay = max(0, delay - elapsed)
                if sleepDelay > 0 {
                    try? await ContinuousClock().sleep(for: .seconds(sleepDelay))
                }
                guard !Task.isCancelled,
                    let self,
                    let sessionStore
                else {
                    return
                }

                self.refreshShellActivity(in: sessionStore)
                elapsed = delay
            }
            // Safe only because there is no suspension point between the final
            // refresh and this line: a replacement schedule cancels this task,
            // so a cancelled task returns at the guard above and never reaches
            // here — it can only ever clear its own (current) entry. If you add
            // an `await` after the loop, re-check this for a clobber race.
            self?.shellActivityLifecycleRefreshTasks[paneID] = nil
        }
    }

    private func scheduleShellActivityDebounceRefreshIfNeeded(
        _ hasPendingDebounce: Bool,
        sessionStore: SessionStore,
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        let storeID = ObjectIdentifier(sessionStore)
        shellActivityDebounceRefreshTasks.removeValue(forKey: storeID)?.cancel()
        guard hasPendingDebounce else { return }

        let delay = max(
            SessionStore.shellActivityBusyDebounceInterval,
            SessionStore.shellActivityIdleDebounceInterval
        )
        shellActivityDebounceRefreshTasks[storeID] = Task { @MainActor [weak self, weak sessionStore] in
            do {
                try await clock.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.shellActivityDebounceRefreshTasks[storeID] = nil
            guard let sessionStore else { return }
            self.refreshShellActivity(in: sessionStore)
        }
    }
}
