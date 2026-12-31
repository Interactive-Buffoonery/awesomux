import AwesoMuxBridgeProtocol
import Foundation

extension SessionStore {
    func position(for id: TerminalSession.ID) -> SessionStoreIndex.Position? {
        index.positionsBySessionID[id]
    }

    /// Sole derived-state repair path for store mutations.
    ///
    /// Composition rules:
    /// - Synchronous, non-batching, reentrant-safe.
    /// - Multiple commits per public entry are expected (e.g. closeGroup →
    ///   closeSession×N → removeGroup; applyAgentRuntimeEvent → openDocumentPane
    ///   then later risk reclassify).
    /// - Nested public mutators that each commit are allowed; do not introduce
    ///   deferred/batched commit.
    /// - `now` is shared with reducer timestamps and DEBUG risk asserts (avoid
    ///   60s-boundary flakes).
    /// - Selection `.set` is an unconditional write.
    func commit(_ effect: WorkspaceMutationEffect, now: Date = Date()) {
        #if DEBUG
            precondition(
                !effect.needsFullRebuild
                    || (effect.unreadChange == nil && effect.riskSessionIDs.isEmpty && effect.remotePaneMembership.isEmpty),
                "Full-rebuild effects must not include incremental cache repairs"
            )
        #endif

        if effect.needsFullRebuild {
            let closedCarriers = DaemonGCPlan.closedRemoteCarrierSessionIDs(
                previous: remoteCarrierSessionIDs, groups: mutableGroups)
            remoteCarrierSessionIDs = DaemonGCPlan.remoteCarrierSessionIDs(in: mutableGroups)
            if !closedCarriers.isEmpty {
                remoteCarrierCloseHandler?(Array(closedCarriers))
            }
            reconcileLocalAPIAssignments()
            rebuildDerivedState(now: now)
        } else {
            applyUnreadChange(effect.unreadChange)
            for (paneID, isRemote) in effect.remotePaneMembership {
                if isRemote {
                    index.remotePaneIDs.insert(paneID)
                } else {
                    index.remotePaneIDs.remove(paneID)
                }
            }
            for sessionID in effect.riskSessionIDs {
                reclassifyRiskMembership(sessionID: sessionID)
            }
            #if DEBUG
                if !effect.riskSessionIDs.isEmpty {
                    assertQuitRiskCacheMatches(now: now)
                }
            #endif
        }

        // Every mutation of what the lift predicate reads — a pane's
        // `attentionReason` and the session roster — routes through here, so
        // this is where a workspace that just started (or stopped) needing input
        // enters or leaves the ordered lifted list. NOT every `mutableGroups` write:
        // selection, focus, shell activity, the freshness stamp, and the
        // per-pane rename/color/mute edits all mutate `mutableGroups` without
        // committing. A future attention write modeled on `setActivePane` would
        // therefore drift the section silently — commit it, or reconcile it
        // itself. Runs before the selection write so an observer woken by that
        // write already sees a reconciled section.
        reconcileLiftedSessionIDs()
        reconcileActionableAgentPaneIDs()
        recordLocalAPIAttentionChanges(at: now)

        if case .set(let sessionID) = effect.selection {
            // Unconditional write: same-value re-assign must still publish.
            selectedSessionID = sessionID
        }
    }

    private func rebuildDerivedState(now: Date = Date()) {
        if mutableGroups.contains(where: { $0.automaticColor == nil }) {
            // Initialization and structural mutations already schedule consumers;
            // seed before they render so legacy groups keep their current colors.
            withSilentGroupMutation { groups in
                for index in groups.indices {
                    groups[index].rememberAutomaticColor(at: index)
                }
            }
        }
        index = SessionStoreIndex.build(from: mutableGroups)
        unreadNotificationTotal = index.unreadNotificationTotal
        shellActivityReducer.prune(livePaneIDs: index.livePaneIDs)
        runtimeEventReducer.prune(livePaneIDs: index.livePaneIDs)
        // Same lifetime rule as the two reducers above. Pruning here rather than
        // in `updateUnansweredTurn` keeps every "this pane is gone" path — close,
        // split collapse, bulk restore — covered by one sweep. No reconcile call:
        // this runs inside `commit`, whose own `reconcileLiftedSessionIDs` has
        // not happened yet, and a dead pane's session is already gone from the
        // walk it performs.
        unansweredTurns = unansweredTurns.filter { index.livePaneIDs.contains($0.key) }

        #if DEBUG
            let allIDs = mutableGroups.flatMap { $0.sessions.map(\.id) }
            if Set(allIDs).count == allIDs.count {
                let computedTotal = mutableGroups.reduce(0) { total, group in
                    total + group.sessions.reduce(0) { $0 + $1.unreadNotificationCount }
                }
                assert(
                    unreadNotificationTotal == computedTotal,
                    "unreadNotificationTotal cache drift detected"
                )
            }
            assertQuitRiskCacheMatches(now: now)
        #endif

        // Prune pins to live sessions here — every structural mutation (close,
        // remove group, restore) routes through this rebuild, so no per-callsite
        // cleanup can be missed. Guarded write: @Observable fires on every set.
        if pinnedSessionIDs.contains(where: { index.positionsBySessionID[$0] == nil }) {
            pinnedSessionIDs.removeAll { index.positionsBySessionID[$0] == nil }
        }
        reconcileLiveTitleBoxes()
    }

    func recordRecentlyClosed(_ entry: RecentlyClosedWorkspace, now: Date) {
        RecentlyClosedWorkspaceReducer.recordPersisted(
            entry,
            recentlyClosed: &recentlyClosed,
            lastClosedTransient: &lastClosedTransient,
            now: now
        )
    }

    private func applyUnreadChange(_ change: WorkspaceAttentionReducer.UnreadChange?) {
        guard let change else { return }
        unreadNotificationTotal += change.newCount - change.oldCount
    }

    /// Reclassifies one session after a mutation to the fields that
    /// `SessionStoreIndex.classifySessionRisk` reads. Keeping this private beside
    /// `commit` makes the transaction entry point the only cache writer.
    private func reclassifyRiskMembership(sessionID: TerminalSession.ID) {
        guard let position = position(for: sessionID) else {
            index.durableAtRiskSessionIDs.remove(sessionID)
            index.freshnessCandidateSessionIDs.remove(sessionID)
            return
        }
        switch SessionStoreIndex.classifySessionRisk(
            mutableGroups[position.groupIndex].sessions[position.sessionIndex]
        ) {
        case .durable:
            index.durableAtRiskSessionIDs.insert(sessionID)
            index.freshnessCandidateSessionIDs.remove(sessionID)
        case .freshnessCandidate:
            index.durableAtRiskSessionIDs.remove(sessionID)
            index.freshnessCandidateSessionIDs.insert(sessionID)
        case .safe:
            index.durableAtRiskSessionIDs.remove(sessionID)
            index.freshnessCandidateSessionIDs.remove(sessionID)
        }
    }

    func scheduleAcknowledgementForSelectedSession() {
        // The dwell can be armed without a selection change — clicking into the
        // terminal of an already-selected workspace that just started needing
        // input routes here via `setActivePane`/`focusPane`. Refreshing at the
        // one choke point every arming path shares captures the sticky before
        // the dwell can acknowledge the row out from under the reader.
        refreshAttentionSticky()

        let baseline: SelectionAcknowledgementBaseline?
        if let selectedSessionID,
            let position = position(for: selectedSessionID)
        {
            let session = mutableGroups[position.groupIndex].sessions[position.sessionIndex]
            let activePane = session.layout.pane(id: session.activePaneID)
            baseline = SelectionAcknowledgementBaseline(
                activePaneID: session.activePaneID,
                paneUnreadCount: activePane?.unreadNotificationCount ?? 0
            )
        } else {
            baseline = nil
        }

        acknowledgementCoordinator.schedule(
            selectedSessionID: selectedSessionID,
            baseline: baseline
        ) { [weak self] selectedSessionID, baseline in
            guard let self,
                self.selectedSessionID == selectedSessionID,
                let position = self.position(for: selectedSessionID)
            else {
                return
            }

            let current = self.mutableGroups[position.groupIndex].sessions[position.sessionIndex]
            // The dwell baselined on the active pane; if the active pane changed
            // mid-dwell the baseline no longer applies, so bail.
            guard current.activePaneID == baseline.activePaneID else {
                return
            }
            let currentPane = current.layout.pane(id: current.activePaneID)
            let currentPaneUnread = currentPane?.unreadNotificationCount ?? 0
            guard currentPaneUnread <= baseline.paneUnreadCount else {
                return
            }
            // Reading a blocking prompt is not answering it. The dwell is
            // ack-on-read (ADR-0003), which fits a bell or background output —
            // seeing it IS the whole response. A `.permissionPrompt` /
            // `.userInputRequired` still blocks the agent after it has been
            // read, so passively clearing it drops the row out of Needs Input
            // while the agent sits stalled, and nothing necessarily re-asserts
            // the reason (a pending bridge permission needs no further count
            // change). Mark as seen also preserves these; actual input or the
            // deliberate Clear All Notifications escape hatch can clear them.
            guard currentPane?.attentionReason?.awaitsExplicitAnswer != true else {
                return
            }

            // Selection dwell acks the ACTIVE pane only — a sibling pane still
            // needing input keeps the workspace row loud (ADR-0003 amendment).
            // Passive, so it keeps the sticky: the row stays in Needs Input
            // until the user navigates away or evicts it deliberately.
            self.acknowledgeSession(
                id: selectedSessionID,
                releasesAttentionSticky: false,
                answersUnansweredTurn: false
            )
        }
    }
}
