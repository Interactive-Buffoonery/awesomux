import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import Observation
import SwiftUI
#if DEBUG
    import os
#endif

extension TerminalPanelController {
    /// Free the floating slot belonging to a specific parent workspace. Called
    /// when that workspace is closed — without this the slot's libghostty
    /// surface, child shell, and SessionStore leak until app quit (no UI handle
    /// reaches a slot whose parent row is gone from the sidebar).
    func evictFloatingSlot(for workspaceID: TerminalSession.ID) {
        guard let slots else { return }
        #if DEBUG
            assert(panel?.isInsidePointerRekey != true, "evict during pointer re-key")
        #endif
        let evictsActiveSlot = slots.activeWorkspaceID == workspaceID
        if evictsActiveSlot {
            deactivateFloatingPanel()
        }
        cancelPromotion()
        resetDismissConfirmation()
        tearDownFloatingSlot(workspaceID: workspaceID, runtime: lastSeenRuntime)
        // The workspace is gone; its floating panel can never be "open" again.
        slots.markClosed(workspaceID)
        if evictsActiveSlot {
            // The visible panel is backed by the dropped store.
            presentation = .closed
            panelUserPositioned = false
            slots.setActive(nil)
        }
        slots.recomputeBackgroundedRunningWork(isVisible: isVisible)
        workspacesWithBackgroundedRunningWork = slots.workspacesWithBackgroundedRunningWork
    }

    func evictFloatingSlotsForClosedWorkspaces(in sessionStore: SessionStore) {
        guard let slots else { return }
        let liveWorkspaceIDs = Set(sessionStore.groups.flatMap(\.sessions).map(\.id))
        for workspaceID in slots.workspaceIDs
        where workspaceID != FloatingSlotBook.unattachedWorkspaceID
            && !liveWorkspaceIDs.contains(workspaceID)
        {
            evictFloatingSlot(for: workspaceID)
        }
    }

    /// Free a floating slot's libghostty surfaces and drop the store. The next
    /// summon for this workspace allocates a fresh shell.
    func tearDownFloatingSlot(
        workspaceID: TerminalSession.ID,
        runtime: GhosttyRuntime?
    ) {
        guard let store = slots?.removeStore(for: workspaceID) else {
            return
        }
        if let runtime {
            for session in store.groups.flatMap(\.sessions) {
                runtime.discardSurfaces(for: session)
            }
        }
    }

    func dismissalDecision(
        source: DismissSource
    ) -> FloatingPanelDismissConfirmationState.Decision {
        let hasDiscardRisk: Bool
        if let workspaceID = slots?.activeWorkspaceID,
            let store = slots?.store(for: workspaceID)
        {
            lastSeenRuntime?.refreshTerminalQuitConfirmationRisks(in: store)
            // Close-scoped, not quit-scoped: dismiss discards the slot's
            // surfaces and kills the daemon, so a bridged pane away from its
            // prompt (quit-safe but close-risky) must still confirm (INT-772).
            hasDiscardRisk = !store.sessionsAtRiskOnClose().isEmpty
        } else {
            hasDiscardRisk = false
        }

        let decision = dismissConfirmation.decision(
            hasDiscardRisk: hasDiscardRisk,
            source: source.confirmationRequestSource
        )
        focusState.discardConfirmationPending = dismissConfirmation.isPending
        return decision
    }

    func resetDismissConfirmation() {
        pendingDismissConfirmationResetWork?.cancel()
        pendingDismissConfirmationResetWork = nil
        dismissConfirmation.reset()
        focusState.discardConfirmationPending = false
    }

    func scheduleDismissConfirmationExpiration() {
        pendingDismissConfirmationResetWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.resetDismissConfirmation()
            }
        }
        pendingDismissConfirmationResetWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + FloatingPanelDismissConfirmationState.pendingConfirmationTimeout,
            execute: work
        )
    }

    func promoteActiveSlot(
        into sessionStore: SessionStore,
        groupName: String
    ) {
        guard let slots, pendingPromotionTask == nil,
            let workspaceID = slots.activeWorkspaceID,
            let floatingStore = slots.store(for: workspaceID),
            let promotedSession = floatingStore.selectedSession
        else {
            return
        }

        let motion = FloatingPanelPromotionMotion.resolved(
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
        let promotedSessionID = promotedSession.id
        let promotedPaneID = promotedSession.activePaneID
        self.promotedSessionID = promotedSessionID
        // Let cancellation finish any already-committed migration step.
        promotionInFlight = InFlightPromotion(
            workspaceID: workspaceID,
            session: promotedSession,
            sessionStore: sessionStore,
            didInsert: false,
            didDetach: false
        )

        pendingPromotionTask = Task { @MainActor [weak self, weak sessionStore] in
            guard let self, let sessionStore else { return }
            // Always clear the re-entry guard, even on cancellation.
            defer { self.pendingPromotionTask = nil }

            await self.waitForMotion(motion.compressDelay)
            guard !Task.isCancelled else { return }
            if motion.compressDelay > .zero {
                withAnimation(.easeOut(duration: 0.08)) {
                    self.focusState.promotionPhase = .compressing
                }
            }

            await self.waitForMotion(motion.tabInsertionDelay - motion.compressDelay)
            guard !Task.isCancelled else { return }
            let tabAnimation: Animation? =
                motion.tabInsertionDuration == 0
                ? nil
                : .easeOut(duration: motion.tabInsertionDuration)
            withAnimation(tabAnimation) {
                sessionStore.insertSession(
                    promotedSession,
                    groupName: groupName,
                    select: false
                )
            }
            self.promotionInFlight?.didInsert = true

            await self.finishPromotion(
                motion: motion, workspaceID: workspaceID, sessionStore: sessionStore, promotedSessionID: promotedSessionID,
                promotedPaneID: promotedPaneID)
        }
    }

    private func finishPromotion(
        motion: FloatingPanelPromotionMotion, workspaceID: TerminalSession.ID, sessionStore: SessionStore,
        promotedSessionID: TerminalSession.ID, promotedPaneID: TerminalPane.ID
    ) async {
        await self.waitForMotion(motion.dismissDelay - motion.tabInsertionDelay)
        guard !Task.isCancelled else { return }
        // INT-799: a workspace switch mid-animation leaves the shared panel
        // showing another workspace's slot. Always settle this promotion's
        // slot (the session already lives in the main store, so skipping
        // detach would leave dual ownership), but capture panel ownership
        // before detach nils the active slot so the selection/focus steps
        // below don't hijack the main window from the now-visible workspace.
        let ownsVisiblePanel = self.slots?.activeWorkspaceID == workspaceID
        self.detachPromotedSlot(workspaceID: workspaceID)
        self.promotionInFlight?.didDetach = true
        // Selection the user currently sees, captured before the settle sleep.
        let selectionAtDetach = sessionStore.selectedSessionID

        await self.waitForMotion(motion.selectionDelay - motion.dismissDelay)
        guard !Task.isCancelled else { return }
        // INT-799: `ownsVisiblePanel` was snapshotted before this await; a
        // workspace switch or a re-opened floating panel during the settle
        // sleep makes it stale. Mirror cancelPromotion's ownership gate but
        // revalidate against the *current* state before taking selection or
        // focus, so a completion that lands after the user moved on can't
        // yank the main window away from what they chose: only proceed if
        // this promotion still owned the panel, no floating slot has since
        // become active, and the main-store selection is still untouched.
        if ownsVisiblePanel,
            self.slots?.activeWorkspaceID == nil,
            sessionStore.selectedSessionID == selectionAtDetach
        {
            sessionStore.selectedSessionID = promotedSessionID
            self.promotionPulseSessionID = promotedSessionID
            self.focusPromotedSession(sessionID: promotedSessionID, paneID: promotedPaneID)
        }

        let pulseClearDelay = motion.settleDelay - motion.selectionDelay
        if pulseClearDelay > .zero {
            await self.waitForMotion(pulseClearDelay)
        } else {
            await Task.yield()
        }
        guard !Task.isCancelled else { return }
        self.promotionPulseSessionID = nil
        self.promotedSessionID = nil
        self.focusState.promotionPhase = .idle
        self.promotionInFlight = nil
    }

    private func detachPromotedSlot(workspaceID: TerminalSession.ID) {
        guard let slots else { return }
        // INT-799: the panel and active slot are shared across workspaces, so
        // only touch the visible window when this promotion still owns it — a
        // switch to another workspace mid-promotion must not order out or
        // deactivate the panel now showing that other workspace. State
        // settlement (markClosed/removeStore) is unconditional so the promoted
        // session never lives in both the floating and main stores.
        if slots.activeWorkspaceID == workspaceID {
            pendingFocusWork?.cancel()
            pendingFocusWork = nil
            resetDismissConfirmation()
            deactivateFloatingPanel()
            presentation = .closed
            // A dragged-then-promoted panel must re-center on the next summon,
            // mirroring the dismiss/hide/evict position resets.
            panelUserPositioned = false
            slots.setActive(nil)
        }
        slots.markClosed(workspaceID)
        slots.removeStore(for: workspaceID)
        slots.recomputeBackgroundedRunningWork(isVisible: isVisible)
        workspacesWithBackgroundedRunningWork = slots.workspacesWithBackgroundedRunningWork
    }

    func cancelPromotion() {
        pendingPromotionTask?.cancel()
        pendingPromotionTask = nil
        focusState.promotionPhase = .idle
        promotedSessionID = nil
        promotionPulseSessionID = nil
        // If insertion already committed, detach the floating copy so the same
        // session ID cannot live in both stores.
        if let promotion = promotionInFlight {
            if promotion.didInsert, !promotion.didDetach {
                // INT-799: the panel and active slot are shared across
                // workspaces. Resolve ownership BEFORE detach (detach clears the
                // active slot when it owns it, so reading after would always read
                // false) so a switch-away mid-promotion is seen. The data move is
                // unconditional — the insert already happened, so detach must run
                // or the session lives in both stores — but reassert selection
                // only when this promotion still owns the visible panel.
                // Otherwise a cancel that lands after the user switched to a
                // workspace with no open panel would bounce selection back to the
                // promoted terminal and undo their switch.
                let ownsVisiblePanel = slots?.activeWorkspaceID == promotion.workspaceID
                detachPromotedSlot(workspaceID: promotion.workspaceID)
                if ownsVisiblePanel {
                    promotion.sessionStore.selectedSessionID = promotion.session.id
                }
            }
            promotionInFlight = nil
        }
    }
}
