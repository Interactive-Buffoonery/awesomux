import AwesoMuxBridgeProtocol
import Foundation
import UnicodeHygiene

struct SessionRestoreReducer: Sendable {
    struct RestoredSessionComponents: Sendable {
        var groups: [SessionGroup]
        var selectedSessionID: TerminalSession.ID?
        var recentlyClosed: [RecentlyClosedWorkspace]
        var pinnedSessionIDs: [TerminalSession.ID]
        var sanitizationSummary: SessionRestoreSanitizationSummary
    }

    // Use-time layout-depth cap. `TerminalSplit.maxDecodedSplitDepth` (the
    // decode-time bound) is deliberately kept above this so legal-depth layouts
    // decode and are collapsed here rather than thrown at decode — keep that
    // ordering if this value changes.
    static let maxRestoredLayoutDepth = 64

    static func restoredComponents(
        from snapshot: SessionSnapshot,
        now: Date = Date()
    ) -> RestoredSessionComponents {
        let incomingSessionIDCounts = Dictionary(
            snapshot.groups.flatMap(\.sessions).map { ($0.id, 1) },
            uniquingKeysWith: +
        )
        let duplicatedIncomingSessionIDs = Set(
            incomingSessionIDCounts.compactMap { id, count in count > 1 ? id : nil }
        )
        // Two namespaces, matching the repair domains below: splits are
        // deduped via `seenSplitIDs`; panes, document groups, and document
        // tabs share `seenPaneIDs`.
        var incomingSplitIDCounts: [UUID: Int] = [:]
        var incomingLeafIDCounts: [UUID: Int] = [:]
        for session in snapshot.groups.flatMap(\.sessions) {
            countLayoutIDs(in: session.layout, splits: &incomingSplitIDCounts, leaves: &incomingLeafIDCounts)
        }
        let duplicatedIncomingSplitIDs = Set(
            incomingSplitIDCounts.compactMap { id, count in count > 1 ? id : nil }
        )
        let duplicatedIncomingLeafIDs = Set(
            incomingLeafIDCounts.compactMap { id, count in count > 1 ? id : nil }
        )
        var seenSessionIDs = Set<TerminalSession.ID>()
        var seenSplitIDs = Set<TerminalSplit.ID>()
        var seenPaneIDs = Set<TerminalPane.ID>()
        var seenTerminalSessionIDs = Set<TerminalSessionID>()
        var sanitizationSummary = SessionRestoreSanitizationSummary(
            droppedDocumentTabs: snapshot.droppedDocumentTabCountDuringDecoding
        )

        var restoredGroups: [SessionGroup] = []
        for group in snapshot.groups {
            // A confusable (mixed-script) persisted name is a *policy*
            // rejection, not an unusable value: quarantine the group under the
            // canonical default name so its sessions survive, and count it as
            // an adjustment — never a drop.
            let restoredName =
                UnicodeHygiene.hasSuspiciousScriptMixing(group.name)
                ? SessionStoreText.canonicalDefaultGroupName
                : SessionStoreText.sanitizedGroupName(group.name)
            guard !restoredName.isEmpty else {
                sanitizationSummary.droppedGroups += 1
                continue
            }

            if restoredName != group.name {
                sanitizationSummary.groupNameAdjustments += 1
            }

            // Copy-mutate instead of re-init so fields this pass doesn't touch
            // (`remote`, and anything added to SessionGroup later) survive the
            // rebuild; defaulted params could silently drop them.
            var restoredGroup = group
            restoredGroup.name = restoredName
            restoredGroup.sessions = group.sessions.enumerated().map { offset, session in
                restoredSession(
                    from: session,
                    legacyExecutionPlan: group.remote
                        .map { .ssh(SSHExecution(target: $0)) }
                        ?? .local,
                    fallbackIndex: offset + 1,
                    seenSessionIDs: &seenSessionIDs,
                    seenSplitIDs: &seenSplitIDs,
                    seenPaneIDs: &seenPaneIDs,
                    seenTerminalSessionIDs: &seenTerminalSessionIDs,
                    sanitizationSummary: &sanitizationSummary
                )
            }
            restoredGroups.append(restoredGroup)
        }

        var mergedGroups: [SessionGroup] = []
        // Synthetic names must dodge EVERY restored name, not just the ones
        // merged so far — otherwise a renamed "name 2" swallows a legitimate
        // later group that was always called "name 2".
        var reservedNames = restoredGroups.map(\.name)
        for group in restoredGroups {
            if let existingIndex = mergedGroups.firstIndex(where: {
                $0.name.caseInsensitiveCompare(group.name) == .orderedSame
            }) {
                if mergedGroups[existingIndex].remote == group.remote {
                    sanitizationSummary.mergedGroups += 1
                    mergedGroups[existingIndex].sessions.append(contentsOf: group.sessions)
                } else {
                    // Never fold sessions across a local/remote (or cross-host)
                    // boundary: the absorbed sessions would inherit the winning
                    // group's transport, silently landing "remote" panes in a
                    // local shell or pointing local panes at an SSH host
                    // (ADR-0022). Keep the group, renamed — name uniqueness must
                    // hold because addSession(groupName:) routes by name.
                    var quarantined = group
                    quarantined.name = disambiguatedName(
                        for: group.name,
                        reserved: reservedNames
                    )
                    reservedNames.append(quarantined.name)
                    sanitizationSummary.groupNameAdjustments += 1
                    mergedGroups.append(quarantined)
                }
            } else {
                mergedGroups.append(group)
            }
        }

        var groups = mergedGroups
        reassignDuplicateGroupIDs(
            in: &groups,
            sanitizationSummary: &sanitizationSummary
        )

        // Re-minting one duplicate makes the old ID ambiguous: a kept origin
        // could return its pane into an unrelated surviving row, fail its
        // pane-identity guard forever, or recreate a split id that restore
        // handed to another live layout. Dropping it only greys out Return.
        for groupIndex in groups.indices {
            for sessionIndex in groups[groupIndex].sessions.indices {
                guard let origin = groups[groupIndex].sessions[sessionIndex].moveOrigin else { continue }
                let siblingDuplicated =
                    switch origin.sibling {
                    case let .pane(id): duplicatedIncomingLeafIDs.contains(id)
                    case let .split(id): duplicatedIncomingSplitIDs.contains(id)
                    case let .documentGroup(id): duplicatedIncomingLeafIDs.contains(id)
                    }
                if duplicatedIncomingSessionIDs.contains(origin.sourceSessionID)
                    || duplicatedIncomingLeafIDs.contains(origin.paneID)
                    || duplicatedIncomingSplitIDs.contains(origin.parentSplitID)
                    || siblingDuplicated
                {
                    groups[groupIndex].sessions[sessionIndex].moveOrigin = nil
                }
            }
        }

        let restoredSessionIDs = Set(groups.flatMap(\.sessions).map(\.id))

        // Sessions whose IDs get reassigned during sanitization intentionally
        // lose their pin: a duplicated-ID snapshot is already corrupt, and the
        // pin is disposable UI state, not worth chasing across a reassignment.
        var seenPinnedIDs = Set<TerminalSession.ID>()
        let restoredPinned = snapshot.pinnedSessionIDs.filter {
            restoredSessionIDs.contains($0) && seenPinnedIDs.insert($0).inserted
        }

        let restoredSelection: TerminalSession.ID?
        if let selectedSessionID = snapshot.selectedSessionID {
            if restoredSessionIDs.contains(selectedSessionID) {
                restoredSelection = selectedSessionID
            } else if restoredSessionIDs.isEmpty {
                restoredSelection = nil
            } else {
                sanitizationSummary.selectedSessionFallbacks += 1
                restoredSelection = nil
            }
        } else {
            restoredSelection = nil
        }

        let cutoff = now.addingTimeInterval(-RecentlyClosedWorkspaceReducer.recentlyClosedTTL)
        let prunedRecentlyClosed = Array(
            snapshot.recentlyClosed
                .filter { $0.closedAt >= cutoff }
                .prefix(RecentlyClosedWorkspaceReducer.maxRecentlyClosed)
        )

        return RestoredSessionComponents(
            groups: groups,
            selectedSessionID: restoredSelection ?? WorkspaceTreeReducer.firstSessionID(in: groups),
            recentlyClosed: prunedRecentlyClosed,
            pinnedSessionIDs: restoredPinned,
            sanitizationSummary: sanitizationSummary
        )
    }

    private static func countLayoutIDs(
        in layout: TerminalPaneLayout,
        splits: inout [UUID: Int],
        leaves: inout [UUID: Int]
    ) {
        switch layout {
        case let .pane(pane):
            leaves[pane.id, default: 0] += 1
        case let .split(split):
            splits[split.id, default: 0] += 1
            countLayoutIDs(in: split.first, splits: &splits, leaves: &leaves)
            countLayoutIDs(in: split.second, splits: &splits, leaves: &leaves)
        case let .documentGroup(group):
            leaves[group.id, default: 0] += 1
            for tab in group.entries {
                leaves[tab.id, default: 0] += 1
            }
        }
    }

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
        seenSessionIDs: inout Set<TerminalSession.ID>,
        seenSplitIDs: inout Set<TerminalSplit.ID>,
        seenPaneIDs: inout Set<TerminalPane.ID>,
        seenTerminalSessionIDs: inout Set<TerminalSessionID>,
        sanitizationSummary: inout SessionRestoreSanitizationSummary
    ) -> TerminalSession {
        let restoredSessionID: TerminalSession.ID
        if seenSessionIDs.insert(session.id).inserted {
            restoredSessionID = session.id
        } else {
            restoredSessionID = UUID()
            sanitizationSummary.idReassignments += 1
        }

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

        guard layoutDepth(session.layout) <= maxRestoredLayoutDepth else {
            sanitizationSummary.collapsedLayouts += 1
            if fallbackTitle != session.title {
                sanitizationSummary.sessionTitleAdjustments += 1
            }
            if workingDirectoryWasRejected(
                original: session.workingDirectory,
                sanitized: fallbackWorkingDirectory
            ) {
                sanitizationSummary.sessionWorkingDirectoryAdjustments += 1
            }
            return TerminalSession(
                id: restoredSessionID,
                title: fallbackTitle,
                workingDirectory: fallbackWorkingDirectory,
                syntheticTitle: fallbackSyntheticTitle,
                isTitleUserEdited: session.isTitleUserEdited,
                emoji: session.emoji,
                notificationsMuted: session.notificationsMuted,
                moveOrigin: nonSelfReferentialMoveOrigin(
                    session.moveOrigin,
                    originalID: session.id,
                    restoredID: restoredSessionID
                ),
                agentKind: activeAgentKind,
                agentExecutionState: activeExecutionState,
                attentionReason: activeAttentionReason,
                executionPlan: session.activePane?.hasExplicitExecutionPlan == true
                    ? session.activePane?.executionPlan ?? legacyExecutionPlan
                    : legacyExecutionPlan
            )
        }

        guard let restoreInputLayout = session.layout.removingBrowserOnlyGroups() else {
            sanitizationSummary.collapsedLayouts += 1
            return TerminalSession(
                id: restoredSessionID,
                title: fallbackTitle,
                workingDirectory: fallbackWorkingDirectory,
                syntheticTitle: fallbackSyntheticTitle,
                isTitleUserEdited: session.isTitleUserEdited,
                emoji: session.emoji,
                notificationsMuted: session.notificationsMuted,
                moveOrigin: nonSelfReferentialMoveOrigin(
                    session.moveOrigin,
                    originalID: session.id,
                    restoredID: restoredSessionID
                ),
                executionPlan: session.activePane?.hasExplicitExecutionPlan == true
                    ? session.activePane?.executionPlan ?? legacyExecutionPlan
                    : legacyExecutionPlan
            )
        }
        let layoutResult = restoredLayout(
            from: restoreInputLayout,
            seenSplitIDs: &seenSplitIDs,
            seenPaneIDs: &seenPaneIDs,
            seenTerminalSessionIDs: &seenTerminalSessionIDs
        ) { pane in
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
        let normalizedLayout = DocumentGroupMigration.foldingDocumentGroups(
            in: layoutResult.layout
        )
        let paneIDCounts = terminalPaneIDCounts(in: restoreInputLayout)
        let paneIDRemap = unambiguousPaneIDRemap(
            from: restoreInputLayout,
            to: layoutResult.layout,
            originalIDCounts: paneIDCounts
        )
        let layout = remappingDocumentTabAssociations(
            in: normalizedLayout,
            paneIDRemap: paneIDRemap
        )
        sanitizationSummary.idReassignments += layoutResult.idReassignments

        if case .split = session.layout, fallbackTitle != session.title {
            sanitizationSummary.sessionTitleAdjustments += 1
        }

        // A layout with no terminal pane (doc-only root) is invalid. Drop it
        // rather than trapping — `firstPane == nil` means there is nothing to
        // restore, and a preconditionFailure here would be uncatchable and
        // crash-loop the app. Return a fresh default session instead so
        // the slot is usable rather than lost entirely.
        let resolvedActivePane: TerminalPane
        if let restoredActivePaneID = paneIDRemap[session.activePaneID],
            layout.visiblePaneIDs.contains(restoredActivePaneID),
            let activePane = layout.pane(id: restoredActivePaneID)
        {
            resolvedActivePane = activePane
        } else if let firstPane = layout.firstWorkspaceTerminal {
            sanitizationSummary.activePaneFallbacks += 1
            resolvedActivePane = firstPane
        } else {
            sanitizationSummary.collapsedLayouts += 1
            return TerminalSession(
                id: restoredSessionID,
                title: fallbackTitle,
                workingDirectory: fallbackWorkingDirectory,
                syntheticTitle: fallbackSyntheticTitle,
                isTitleUserEdited: session.isTitleUserEdited,
                emoji: session.emoji,
                notificationsMuted: session.notificationsMuted,
                moveOrigin: nonSelfReferentialMoveOrigin(
                    session.moveOrigin,
                    originalID: session.id,
                    restoredID: restoredSessionID
                ),
                executionPlan: session.activePane?.hasExplicitExecutionPlan == true
                    ? session.activePane?.executionPlan ?? legacyExecutionPlan
                    : legacyExecutionPlan
            )
        }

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
            restoredTitle = fallbackTitle
        }

        // The rebuilt panes already carry their preserved kind + restored
        // execution state, so pass no session-level agent params — that would
        // fold over (and clobber) the active pane's restored state.
        return TerminalSession(
            id: restoredSessionID,
            title: restoredTitle,
            workingDirectory: resolvedActivePane.workingDirectory,
            syntheticTitle: fallbackSyntheticTitle,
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
            var idReassignments = 0
            let restoredID: TerminalSplit.ID
            if seenSplitIDs.insert(split.id).inserted {
                restoredID = split.id
            } else {
                restoredID = UUID()
                idReassignments += 1
            }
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
            idReassignments += first.idReassignments + second.idReassignments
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
            var idReassignments = 0
            var groupID = group.id
            if !seenPaneIDs.insert(groupID).inserted {
                repeat { groupID = UUID() } while !seenPaneIDs.insert(groupID).inserted
                idReassignments += 1
            }
            guard !group.isBrowserOnly else { return (layout, 0) }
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

    private static func restoredPane(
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
