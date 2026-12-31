import AwesoMuxBridgeProtocol
import Foundation

extension SessionRestoreReducer {
    /// An origin that points back at its own row — by either the persisted id
    /// or the one restore minted for it — can never return the pane: drop it so
    /// Return greys out instead of failing forever.
    private static func nonSelfReferentialMoveOrigin(
        _ origin: PaneMoveOrigin?,
        originalID: TerminalSession.ID,
        restoredID: TerminalSession.ID
    ) -> PaneMoveOrigin? {
        origin.flatMap {
            $0.sourceSessionID == originalID || $0.sourceSessionID == restoredID ? nil : $0
        }
    }

    static func restoredSession(
        from session: TerminalSession,
        legacyExecutionPlan: PaneExecutionPlan = .local,
        fallbackIndex: Int,
        seen: inout SeenIDs,
        sanitizationSummary: inout SessionRestoreSanitizationSummary
    ) -> TerminalSession {
        let restoredSessionID = seen.sessionID(for: session.id, sanitizationSummary: &sanitizationSummary)
        let fallback = sessionFallback(for: session, fallbackIndex: fallbackIndex)
        guard layoutDepth(session.layout) <= maxRestoredLayoutDepth else {
            sanitizationSummary.collapsedLayouts += 1
            recordCollapsedAdjustments(session, fallback: fallback, sanitizationSummary: &sanitizationSummary)
            return collapsedSession(
                session, id: restoredSessionID, fallback: fallback, legacyExecutionPlan: legacyExecutionPlan,
                preserveAgent: true
            )
        }

        guard let restoreInputLayout = session.layout.removingBrowserOnlyGroups() else {
            sanitizationSummary.collapsedLayouts += 1
            return collapsedSession(session, id: restoredSessionID, fallback: fallback, legacyExecutionPlan: legacyExecutionPlan)
        }
        let layoutResult = restoredLayout(
            from: restoreInputLayout,
            seenSplitIDs: &seen.splitIDs,
            seenPaneIDs: &seen.paneIDs,
            seenTerminalSessionIDs: &seen.terminalSessionIDs
        ) { pane in
            sanitizedPane(
                pane, legacyExecutionPlan: legacyExecutionPlan, fallbackIndex: fallbackIndex, sanitizationSummary: &sanitizationSummary
            )
        }
        let (layout, paneIDRemap) = migratedLayout(from: restoreInputLayout, restored: layoutResult.layout)
        sanitizationSummary.idReassignments += layoutResult.idReassignments

        if case .split = session.layout, fallback.title != session.title {
            sanitizationSummary.sessionTitleAdjustments += 1
        }
        guard
            let activePane = restoredActivePane(
                in: layout, originalID: session.activePaneID, remap: paneIDRemap, sanitizationSummary: &sanitizationSummary
            )
        else {
            sanitizationSummary.collapsedLayouts += 1
            return collapsedSession(session, id: restoredSessionID, fallback: fallback, legacyExecutionPlan: legacyExecutionPlan)
        }
        return rebuiltSession(
            session, id: restoredSessionID, fallback: fallback, layout: layout, resolvedActivePane: activePane
        )
    }

    private static func recordCollapsedAdjustments(
        _ session: TerminalSession, fallback: SessionFallback, sanitizationSummary: inout SessionRestoreSanitizationSummary
    ) {
        if fallback.title != session.title {
            sanitizationSummary.sessionTitleAdjustments += 1
        }
        if workingDirectoryWasRejected(
            original: session.workingDirectory,
            sanitized: fallback.workingDirectory
        ) {
            sanitizationSummary.sessionWorkingDirectoryAdjustments += 1
        }
    }

    private struct SessionFallback {
        let title: String
        let syntheticTitle: SyntheticSessionTitle?
        let workingDirectory: String
        let kind: AgentKind
        let executionState: AgentExecutionState
        let attentionReason: AttentionReason?
    }

    private static func sessionFallback(for session: TerminalSession, fallbackIndex: Int) -> SessionFallback {
        let activeExecutionState = restoredAgentExecutionState(
            session.activePane?.agentExecutionState ?? .idle
        )
        let activeAttentionReason = restoredAttentionReason(session.activePane?.attentionReason)
        let activeAgentKind = restoredAgentKind(
            session.activeAgentKind,
            executionState: activeExecutionState,
            attentionReason: activeAttentionReason
        )
        let sanitizedSessionTitle = SessionStoreText.sanitizedTitle(session.title)
        let fallbackSyntheticTitle =
            sanitizedSessionTitle.isEmpty
            ? SyntheticSessionTitle(agentKind: activeAgentKind, index: fallbackIndex)
            : session.syntheticTitle
        let fallbackTitle =
            fallbackSyntheticTitle?.localizedTitle()
            ?? SessionStoreText.restoredTitle(
                session.title,
                fallbackForAgent: activeAgentKind,
                index: fallbackIndex
            )
        let fallbackWorkingDirectory = WorkingDirectoryValidator.sanitizedRestoredDirectory(
            session.workingDirectory
        )
        return SessionFallback(
            title: fallbackTitle, syntheticTitle: fallbackSyntheticTitle, workingDirectory: fallbackWorkingDirectory,
            kind: activeAgentKind, executionState: activeExecutionState, attentionReason: activeAttentionReason
        )
    }

    private static func collapsedSession(
        _ session: TerminalSession, id restoredSessionID: TerminalSession.ID, fallback: SessionFallback,
        legacyExecutionPlan: PaneExecutionPlan, preserveAgent: Bool = false
    ) -> TerminalSession {
        return TerminalSession(
            id: restoredSessionID,
            title: fallback.title,
            workingDirectory: fallback.workingDirectory,
            syntheticTitle: fallback.syntheticTitle,
            isTitleUserEdited: session.isTitleUserEdited,
            emoji: session.emoji,
            notificationsMuted: session.notificationsMuted,
            moveOrigin: nonSelfReferentialMoveOrigin(
                session.moveOrigin,
                originalID: session.id,
                restoredID: restoredSessionID
            ),
            agentKind: preserveAgent ? fallback.kind : nil,
            agentExecutionState: preserveAgent ? fallback.executionState : nil,
            attentionReason: preserveAgent ? fallback.attentionReason : nil,
            executionPlan: session.activePane?.hasExplicitExecutionPlan == true
                ? session.activePane?.executionPlan ?? legacyExecutionPlan
                : legacyExecutionPlan
        )
    }

    private static func rebuiltSession(
        _ session: TerminalSession, id restoredSessionID: TerminalSession.ID, fallback: SessionFallback,
        layout: TerminalPaneLayout, resolvedActivePane: TerminalPane
    ) -> TerminalSession {
        // Lone-pane carve-out parity with `syncSessionChromeToActivePane`: a
        // pinned lone pane owns the workspace title, so a snapshot whose
        // persisted session title drifted from the pin must not restore stale
        // chrome (it would otherwise sit wrong until the first OSC tick
        // re-syncs). A user-renamed workspace still wins.
        let restoredTitle: String
        if !session.isTitleUserEdited,
            layout.paneCount == 1,
            resolvedActivePane.isTitleUserEdited
        {
            restoredTitle = resolvedActivePane.title
        } else {
            restoredTitle = fallback.title
        }

        // The rebuilt panes already carry their preserved kind + restored
        // execution state, so pass no session-level agent params — that would
        // fold over (and clobber) the active pane's restored state.
        return TerminalSession(
            id: restoredSessionID,
            title: restoredTitle,
            workingDirectory: resolvedActivePane.workingDirectory,
            syntheticTitle: fallback.syntheticTitle,
            isTitleUserEdited: session.isTitleUserEdited,
            emoji: session.emoji,
            notificationsMuted: session.notificationsMuted,
            moveOrigin: nonSelfReferentialMoveOrigin(
                session.moveOrigin,
                originalID: session.id,
                restoredID: restoredSessionID
            ),
            layout: layout,
            activePaneID: resolvedActivePane.id
        )
    }
}
