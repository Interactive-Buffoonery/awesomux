import AwesoMuxBridgeProtocol
import Foundation
import UnicodeHygiene

extension SessionRestoreReducer {
    /// Exhaustive so a new `AgentExecutionState` case forces a decision here
    /// instead of silently falling into a default. Policy per case:
    /// - `.waiting`: round-trips. It's the hook side-channel's live
    ///   permission-prompt signal (see `restoredAttentionReason` above) and is
    ///   the one state that genuinely survives a restart unresolved.
    /// - `.running` / `.thinking` / `.output`: clamp to `.idle`. These only
    ///   mean something while the process that produced them is alive; a
    ///   restored session has no live process, so keeping them would badge a
    ///   session as busy when nothing is actually running.
    /// - `.done` / `.error`: clamp to `.idle`. Both are terminal-but-quiet
    ///   states rendered as one-shot completion/error indicators tied to the
    ///   run that produced them; restore has no way to re-attach that run, so
    ///   preserving them would show a stale badge with no way to resolve it.
    /// - `.idle`: round-trips (no-op).
    static func restoredAgentExecutionState(
        _ state: AgentExecutionState
    ) -> AgentExecutionState {
        switch state {
        case .waiting:
            return .waiting
        case .idle, .running, .thinking, .output, .done, .error:
            return .idle
        }
    }

    static func restoredAgentKind(
        _ kind: AgentKind,
        executionState: AgentExecutionState,
        attentionReason: AttentionReason?
    ) -> AgentKind {
        // Callers pass already-restored state/reason: stale execution states have
        // been clamped to idle and non-live attention reasons have been dropped.
        guard kind != .shell else { return .shell }

        if executionState == .waiting || attentionReason != nil {
            return kind
        }

        return .shell
    }

    /// Relaunch policy: a live permission prompt / user-input-required
    /// survives quit and restores badged, because the agent is genuinely still
    /// blocked waiting on the user. Every other reason — a bell, a desktop
    /// notification, a process error, or an `.unknown` — is treated as stale
    /// runtime noise and cleared on restore.
    static func restoredAttentionReason(
        _ reason: AttentionReason?
    ) -> AttentionReason? {
        switch reason {
        case .userInputRequired, .permissionPrompt:
            return reason
        case .bell, .desktopNotification, .processError, .unknown, .none:
            return nil
        }
    }

    static func layoutDepth(_ layout: TerminalPaneLayout) -> Int {
        switch layout {
        case .pane:
            return 1
        case let .split(split):
            return 1 + max(layoutDepth(split.first), layoutDepth(split.second))
        case .documentGroup:
            return 1
        }
    }

    static func workingDirectoryWasRejected(original: String, sanitized: String) -> Bool {
        sanitized == "~" && original != "~"
    }

    static func terminalPaneIDCounts(
        in layout: TerminalPaneLayout
    ) -> [TerminalPane.ID: Int] {
        layout.paneIDs.reduce(into: [:]) { counts, id in
            counts[id, default: 0] += 1
        }
    }

    static func unambiguousPaneIDRemap(
        from originalLayout: TerminalPaneLayout,
        to restoredLayout: TerminalPaneLayout,
        originalIDCounts: [TerminalPane.ID: Int]
    ) -> [TerminalPane.ID: TerminalPane.ID] {
        var remap: [TerminalPane.ID: TerminalPane.ID] = [:]
        for (originalID, restoredID) in zip(originalLayout.paneIDs, restoredLayout.paneIDs)
        where originalIDCounts[originalID] == 1 {
            remap[originalID] = restoredID
        }
        return remap
    }

    /// Remaps document associations through IDs that identify exactly one
    /// original terminal. Missing and repeated IDs fail closed to nil.
    static func remappingDocumentTabAssociations(
        in layout: TerminalPaneLayout,
        paneIDRemap: [TerminalPane.ID: TerminalPane.ID]
    ) -> TerminalPaneLayout {
        guard var group = layout.firstDocumentGroup else {
            return layout
        }
        group.mapDocuments { tab in
            var tab = tab
            tab.associatedTerminalPaneID = tab.associatedTerminalPaneID
                .flatMap { paneIDRemap[$0] }
            return tab
        }
        if let companion = group.companion {
            if let anchor = paneIDRemap[companion.anchorPaneID] {
                group.companion?.anchorPaneID = anchor
            } else {
                group.companion = nil
            }
        }
        return (layout.replacingDocumentGroup(id: group.id, with: group) ?? layout).normalizingCompanion()
    }

    /// Smallest-numbered `"name N"` (N ≥ 2) colliding with no reserved name,
    /// trimming the base so the result respects the group-name cap.
    static func disambiguatedName(
        for baseName: String,
        reserved reservedNames: [String]
    ) -> String {
        var counter = 2
        while true {
            let suffix = " \(counter)"
            let trimmedBase = String(
                baseName.prefix(SessionStoreText.maxGroupNameLength - suffix.count)
            )
            let candidate = trimmedBase + suffix
            let collides = reservedNames.contains {
                $0.caseInsensitiveCompare(candidate) == .orderedSame
            }
            if !collides {
                return candidate
            }
            counter += 1
        }
    }

    static func reassignDuplicateGroupIDs(
        in groups: inout [SessionGroup],
        sanitizationSummary: inout SessionRestoreSanitizationSummary
    ) {
        var seenGroupIDs = Set<SessionGroup.ID>()
        for index in groups.indices {
            let group = groups[index]
            guard !seenGroupIDs.insert(group.id).inserted else {
                continue
            }

            var replacementID = UUID()
            while seenGroupIDs.contains(replacementID) {
                replacementID = UUID()
            }
            seenGroupIDs.insert(replacementID)
            // Mutate only the identity field so newly persisted group fields
            // cannot be silently reset during duplicate-ID repair.
            groups[index].reassignIDForRestore(replacementID)
            sanitizationSummary.idReassignments += 1
        }
    }

    static func restoredPane(
        _ pane: TerminalPane,
        seenPaneIDs: inout Set<TerminalPane.ID>,
        seenTerminalSessionIDs: inout Set<TerminalSessionID>
    ) -> (pane: TerminalPane, idReassignments: Int) {
        var restoredPane = pane
        var idReassignments = 0
        let daemonIDWasSeen =
            !seenTerminalSessionIDs.insert(restoredPane.terminalSessionID).inserted
        if !seenPaneIDs.insert(restoredPane.id).inserted {
            var freshPaneID = UUID()
            while !seenPaneIDs.insert(freshPaneID).inserted {
                freshPaneID = UUID()
            }
            restoredPane = TerminalPane(
                id: freshPaneID,
                terminalSessionID: generateUniqueTerminalSessionID(
                    avoiding: &seenTerminalSessionIDs
                ),
                terminalBackendMetadata: .empty,
                title: restoredPane.title,
                isTitleUserEdited: restoredPane.isTitleUserEdited,
                workingDirectory: restoredPane.workingDirectory,
                color: restoredPane.color,
                agentKind: restoredPane.agentKind,
                // Identity remint starts a fresh daemon: the proving
                // stream is gone (metadata discarded, state reset to
                // .idle), so retained proof would lock a genuine
                // different-provider restart out of the pane. The kind
                // survives only as a reclaimable guess.
                agentKindIsRuntimeEstablished: false,
                agentExecutionState: .idle,
                executionPlan: restoredPane.executionPlan,
                isBrowser: restoredPane.isBrowser,
                browserOrigin: restoredPane.browserOrigin
            )
            idReassignments += 2
        } else if daemonIDWasSeen {
            let terminalSessionID = generateUniqueTerminalSessionID(
                avoiding: &seenTerminalSessionIDs
            )
            restoredPane = TerminalPane(
                id: restoredPane.id,
                terminalSessionID: terminalSessionID,
                terminalBackendMetadata: .empty,
                title: restoredPane.title,
                isTitleUserEdited: restoredPane.isTitleUserEdited,
                workingDirectory: restoredPane.workingDirectory,
                color: restoredPane.color,
                agentKind: restoredPane.agentKind,
                // Same identity-remint rule as the duplicate pane-ID
                // repair above: a fresh daemon's proof cannot transfer.
                agentKindIsRuntimeEstablished: false,
                agentExecutionState: .idle,
                executionPlan: restoredPane.executionPlan,
                isBrowser: restoredPane.isBrowser,
                browserOrigin: restoredPane.browserOrigin
            )
            idReassignments += 1
        }
        return (restoredPane, idReassignments)
    }

    static func generateUniqueTerminalSessionID(
        avoiding seenTerminalSessionIDs: inout Set<TerminalSessionID>,
        generate: () -> TerminalSessionID = TerminalSessionID.generate
    ) -> TerminalSessionID {
        var candidate = generate()
        while !seenTerminalSessionIDs.insert(candidate).inserted {
            candidate = generate()
        }
        return candidate
    }
}
