import AwesoMuxBridgeProtocol
import Foundation

extension SessionRestoreReducer {
    static func migratedLayout(
        from restoreInputLayout: TerminalPaneLayout, restored: TerminalPaneLayout
    ) -> (layout: TerminalPaneLayout, remap: [TerminalPane.ID: TerminalPane.ID]) {
        let normalizedLayout = DocumentGroupMigration.foldingDocumentGroups(
            in: restored
        )
        let paneIDCounts = terminalPaneIDCounts(in: restoreInputLayout)
        let paneIDRemap = unambiguousPaneIDRemap(
            from: restoreInputLayout,
            to: restored,
            originalIDCounts: paneIDCounts
        )
        let layout = remappingDocumentTabAssociations(
            in: normalizedLayout,
            paneIDRemap: paneIDRemap
        )
        return (layout, paneIDRemap)
    }

    static func restoredActivePane(
        in layout: TerminalPaneLayout, originalID: TerminalPane.ID, remap paneIDRemap: [TerminalPane.ID: TerminalPane.ID],
        sanitizationSummary: inout SessionRestoreSanitizationSummary
    ) -> TerminalPane? {
        // A layout with no terminal pane (doc-only root) is invalid. Drop it
        // rather than trapping — `firstPane == nil` means there is nothing to
        // restore, and a preconditionFailure here would be uncatchable and
        // crash-loop the app. Return a fresh default session instead so
        // the slot is usable rather than lost entirely.
        if let restoredActivePaneID = paneIDRemap[originalID],
            layout.visiblePaneIDs.contains(restoredActivePaneID),
            let activePane = layout.pane(id: restoredActivePaneID)
        {
            return activePane
        } else if let firstPane = layout.firstWorkspaceTerminal {
            sanitizationSummary.activePaneFallbacks += 1
            return firstPane
        } else {
            return nil
        }
    }

    static func sanitizedPane(
        _ pane: TerminalPane, legacyExecutionPlan: PaneExecutionPlan, fallbackIndex: Int,
        sanitizationSummary: inout SessionRestoreSanitizationSummary
    ) -> TerminalPane {
        let paneWorkingDirectory = WorkingDirectoryValidator.sanitizedRestoredDirectory(
            pane.workingDirectory
        )
        if workingDirectoryWasRejected(
            original: pane.workingDirectory,
            sanitized: paneWorkingDirectory
        ) {
            sanitizationSummary.paneWorkingDirectoryAdjustments += 1
        }

        let executionState = restoredAgentExecutionState(pane.agentExecutionState)
        let attentionReason = restoredAttentionReason(pane.attentionReason)
        let agentKind = restoredAgentKind(
            pane.agentKind,
            executionState: executionState,
            attentionReason: attentionReason
        )
        let paneTitle = SessionStoreText.restoredTitle(
            pane.title,
            fallbackForAgent: agentKind,
            index: fallbackIndex
        )
        if paneTitle != pane.title {
            sanitizationSummary.paneTitleAdjustments += 1
        }

        // Preserve only still-live restored agent identity. A prompt-ready
        // `.waiting` pane or preserved blocking prompt keeps its provider
        // chrome; stale idle metadata falls back to shell.
        let executionPlan =
            pane.hasExplicitExecutionPlan
            ? pane.executionPlan
            : legacyExecutionPlan
        return TerminalPane(
            id: pane.id,
            terminalSessionID: pane.terminalSessionID,
            terminalBackendMetadata: pane.terminalBackendMetadata,
            title: paneTitle,
            // Drop the freeze if the pinned title sanitized away to a
            // synthetic fallback — a name the user never chose must not stay
            // pinned against the live OSC title.
            isTitleUserEdited: pane.isTitleUserEdited
                && !SessionStoreText.titleSanitizesToFallback(pane.title),
            workingDirectory: paneWorkingDirectory,
            color: pane.color,
            agentKind: agentKind,
            // Keep provenance only when the kind itself survived restore
            // sanitization; a fallback-to-shell pane has no kind to prove.
            agentKindIsRuntimeEstablished: agentKind == pane.agentKind
                && pane.agentKindIsRuntimeEstablished,
            agentExecutionState: executionState,
            attentionReason: attentionReason,
            executionPlan: executionPlan,
            isBrowser: pane.isBrowser,
            browserOrigin: pane.browserOrigin
        )
    }

    static func restoredLayout(
        from layout: TerminalPaneLayout,
        seenSplitIDs: inout Set<TerminalSplit.ID>,
        seenPaneIDs: inout Set<TerminalPane.ID>,
        seenTerminalSessionIDs: inout Set<TerminalSessionID>,
        transformPane: (TerminalPane) -> TerminalPane
    ) -> (layout: TerminalPaneLayout, idReassignments: Int) {
        switch layout {
        case let .pane(pane):
            let restored = restoredPane(
                transformPane(pane),
                seenPaneIDs: &seenPaneIDs,
                seenTerminalSessionIDs: &seenTerminalSessionIDs
            )
            return (.pane(restored.pane), restored.idReassignments)

        case .split(let split):
            let isDuplicate = !seenSplitIDs.insert(split.id).inserted
            let restoredID = isDuplicate ? UUID() : split.id
            let first = restoredLayout(
                from: split.first,
                seenSplitIDs: &seenSplitIDs,
                seenPaneIDs: &seenPaneIDs,
                seenTerminalSessionIDs: &seenTerminalSessionIDs,
                transformPane: transformPane
            )
            let second = restoredLayout(
                from: split.second,
                seenSplitIDs: &seenSplitIDs,
                seenPaneIDs: &seenPaneIDs,
                seenTerminalSessionIDs: &seenTerminalSessionIDs,
                transformPane: transformPane
            )
            let idReassignments = (isDuplicate ? 1 : 0) + first.idReassignments + second.idReassignments
            return (
                .split(
                    TerminalSplit(
                        id: restoredID,
                        orientation: split.orientation,
                        first: first.layout,
                        second: second.layout,
                        firstFraction: split.firstFraction,
                        preservesFraction: split.preservesFraction
                    )
                ),
                idReassignments
            )

        case let .documentGroup(group):
            return restoredDocumentGroup(
                group, seenPaneIDs: &seenPaneIDs, seenTerminalSessionIDs: &seenTerminalSessionIDs,
                transformPane: transformPane
            )
        }
    }

    private static func restoredDocumentGroup(
        _ group: DocumentGroup, seenPaneIDs: inout Set<TerminalPane.ID>,
        seenTerminalSessionIDs: inout Set<TerminalSessionID>, transformPane: (TerminalPane) -> TerminalPane
    ) -> (layout: TerminalPaneLayout, idReassignments: Int) {
        var idReassignments = 0
        var groupID = group.id
        if !seenPaneIDs.insert(groupID).inserted {
            repeat { groupID = UUID() } while !seenPaneIDs.insert(groupID).inserted
            idReassignments += 1
        }
        guard !group.isBrowserOnly else { return (.documentGroup(group), 0) }
        let entries = group.entries.map { entry -> PaneTab in
            switch entry {
            case let .document(document):
                guard !seenPaneIDs.insert(document.id).inserted else { return entry }
                var reminted = document.reminted()
                while !seenPaneIDs.insert(reminted.id).inserted { reminted = document.reminted() }
                idReassignments += 1
                return .document(reminted)
            case let .terminal(pane):
                let restored = restoredPane(
                    transformPane(pane),
                    seenPaneIDs: &seenPaneIDs,
                    seenTerminalSessionIDs: &seenTerminalSessionIDs
                )
                idReassignments += restored.idReassignments
                return .terminal(restored.pane)
            }
        }
        return (
            .documentGroup(group.reidentified(id: groupID, entries: entries)),
            idReassignments
        )
    }
}
