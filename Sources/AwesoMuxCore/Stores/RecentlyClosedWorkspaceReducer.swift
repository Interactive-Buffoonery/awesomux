import AwesoMuxBridgeProtocol
import Foundation

struct RecentlyClosedWorkspaceReducer: Sendable {
    /// Rebuild a closed workspace from its snapshot and insert it, minting fresh
    /// identities only where a stored id collides with a live pane/daemon.
    /// Shared by head reopen and targeted reopen. Callers must only drain the
    /// recovery row after this returns a session id — a layout deeper than the
    /// restore cap, or a document-only entry with no terminal pane, returns nil
    /// without mutating `groups`.
    static func insertReopened(
        entry: RecentlyClosedWorkspace,
        into groups: inout [SessionGroup]
    ) -> TerminalSession.ID? {
        guard
            SessionRestoreReducer.layoutDepth(entry.layout)
                <= SessionRestoreReducer.maxRestoredLayoutDepth
        else {
            return nil
        }
        guard let persistentLayout = entry.layout.removingBrowserOnlyGroups(),
            persistentLayout.firstWorkspaceTerminal != nil
        else {
            return nil
        }

        // When the closed workspace's original group is gone, recreate it (in
        // both empty and non-empty trees) so the workspace comes home to its
        // named group rather than being dumped into whichever group happens to
        // be first. The new group is appended at index == groups.count.
        let liveGroupIndex = groups.firstIndex(where: { $0.id == entry.groupID })
        let groupIndex = liveGroupIndex ?? groups.count
        let destinationCount = liveGroupIndex.map { groups[$0].sessions.count } ?? 0
        let insertionIndex =
            liveGroupIndex != nil
            ? max(0, min(entry.indexInGroup, destinationCount))
            : destinationCount

        guard let restored = reopenedSession(entry, layout: persistentLayout, groups: groups, insertionIndex: insertionIndex) else {
            return nil
        }
        if groupIndex == groups.count {
            // We only reach the append when no live group matched entry.groupID,
            // so a collision here is currently unreachable. Keep the dedup as
            // cheap insurance against a future refactor: a duplicate group ID
            // desyncs SessionStoreIndex lookup state, so mint a fresh one rather
            // than trust the stored ID (mirrors the restore path's dedup).
            let liveGroupIDs = Set(groups.map(\.id))
            let groupID = liveGroupIDs.contains(entry.groupID) ? UUID() : entry.groupID
            // A newly created namesake can have a different remote target.
            // Disambiguate the restored name as on launch: merging by name
            // could change where the session runs, and duplicate names break
            // routing in `addSession` and `insertSession`.
            let lookupName = SessionStoreText.groupLookupKey(entry.groupName)
            let groupName =
                WorkspaceTreeReducer.containsGroup(in: groups, named: lookupName)
                ? SessionRestoreReducer.disambiguatedName(
                    for: lookupName,
                    reserved: groups.map(\.name)
                )
                : lookupName
            // Recreate a deleted group with its captured SSH target so a remote
            // workspace cannot silently reopen locally. The first reopen sets
            // the target. Later entries use the live group even if it was
            // retargeted between closes.
            groups.append(
                SessionGroup(
                    id: groupID,
                    name: groupName,
                    remote: entry.groupRemote,
                    sessions: []
                ))
        }
        groups[groupIndex].sessions.insert(restored, at: insertionIndex)
        return restored.id
    }

    private static func reopenedSession(
        _ entry: RecentlyClosedWorkspace, layout persistentLayout: TerminalPaneLayout,
        groups: [SessionGroup], insertionIndex: Int
    ) -> TerminalSession? {
        let collisions = liveIdentities(in: groups)
        var seenTerminalSessionIDs = collisions.terminalSessions
        var seenPaneIDs = collisions.panes
        let paneIDCounts = SessionRestoreReducer.terminalPaneIDCounts(in: persistentLayout)
        let reidentifiedLayout = reidentifiedLayout(
            persistentLayout,
            indexHint: insertionIndex + 1,
            legacyExecutionPlan: entry.groupRemote.map {
                PaneExecutionPlan.ssh(SSHExecution(target: $0))
            } ?? .local,
            seenTerminalSessionIDs: &seenTerminalSessionIDs,
            seenPaneIDs: &seenPaneIDs
        )
        let normalizedLayout = DocumentGroupMigration.foldingDocumentGroups(
            in: reidentifiedLayout
        )
        let paneIDRemap = SessionRestoreReducer.unambiguousPaneIDRemap(
            from: persistentLayout,
            to: reidentifiedLayout,
            originalIDCounts: paneIDCounts
        )
        let restoredLayout = SessionRestoreReducer.remappingDocumentTabAssociations(
            in: normalizedLayout,
            paneIDRemap: paneIDRemap
        )
        // Prefer the remapped original active pane; fall back to the first
        // terminal pane. If the restored layout has no terminal pane at all
        // (a doc-only entry that should never have been persisted), bail
        // rather than trapping in `firstPaneID`.
        guard
            let restoredActivePaneID = paneIDRemap[entry.activePaneID]
                ?? restoredLayout.firstWorkspaceTerminal?.id
        else {
            return nil
        }
        // Preserve the workspace identity when it is still available. Pane
        // move origins name their source workspace by this id, so reminting an
        // uncontested id would strand a valid pending Return action.
        let restoredSessionID =
            collisions.sessions.contains(entry.sessionID)
            ? UUID()
            : entry.sessionID

        return makeSession(
            entry, id: restoredSessionID, layout: (restoredLayout, restoredActivePaneID), groups: groups, insertionIndex: insertionIndex)
    }

    private static func makeSession(
        _ entry: RecentlyClosedWorkspace, id restoredSessionID: TerminalSession.ID, layout: (TerminalPaneLayout, TerminalPane.ID),
        groups: [SessionGroup], insertionIndex: Int
    ) -> TerminalSession {
        let (restoredLayout, restoredActivePaneID) = layout
        // Recently closed entries come from live sessions we already trusted;
        // avoid synchronous cwd validation on reopen so remote or unmounted
        // paths are preserved for the terminal to handle.
        let activeCwd =
            restoredLayout.pane(id: restoredActivePaneID)?.workingDirectory
            ?? restoredLayout.firstPane?.workingDirectory
            ?? "~"
        let resolvedEntryTitle = RecentlyClosedWorkspaceTitleResolver.resolvedTitle(
            title: entry.title,
            isTitleUserEdited: entry.isTitleUserEdited,
            agentKind: entry.agentKind,
            workingDirectory: activeCwd
        )
        let fallbackTitle = SessionStoreText.restoredTitle(
            resolvedEntryTitle,
            fallbackForAgent: entry.agentKind,
            index: insertionIndex + 1
        )
        let restoredSyntheticTitle = entry.syntheticTitle.map { candidate in
            let hasCollision = groups.contains { group in
                group.sessions.contains { session in
                    session.syntheticTitle == candidate
                        || session.title == candidate.canonicalTitle
                        || session.title == candidate.localizedTitle()
                }
            }
            return hasCollision
                ? WorkspaceTreeReducer.nextSyntheticSessionTitle(in: groups, for: candidate.agentKind)
                : candidate
        }
        return TerminalSession(
            id: restoredSessionID,
            title: restoredSyntheticTitle?.canonicalTitle ?? fallbackTitle,
            workingDirectory: activeCwd,
            syntheticTitle: restoredSyntheticTitle,
            isTitleUserEdited: entry.isTitleUserEdited,
            emoji: entry.emoji,
            moveOrigin: entry.moveOrigin,
            agentKind: entry.agentKind,
            // No session-level agentState: `reidentifiedLayout` already set each
            // pane's execution state per policy (.waiting round-trips with kept
            // daemon identity, everything else .idle); a session-level value
            // would fold over and clobber the active pane's.
            layout: restoredLayout,
            activePaneID: restoredActivePaneID
        )
    }

    private struct LiveIdentities {
        var sessions = Set<TerminalSession.ID>()
        var terminalSessions = Set<TerminalSessionID>()
        var panes = Set<TerminalPane.ID>()
    }

    private static func liveIdentities(in groups: [SessionGroup]) -> LiveIdentities {
        // Seed the collision sets with every identity already live in the
        // window. The reopened panes keep their own `terminalSessionID` AND their
        // own `pane.id` so they reattach to the still-running daemon and keep
        // receiving its agent events — the agent runtime event file is
        // keyed on `pane.id` (AgentRuntimeEnvironment), so reminting it would
        // reattach the terminal yet silently sever attention/unread/rename
        // events. A stored id that duplicates a LIVE pane's is reassigned
        // instead, so a corrupted-snapshot twin can't alias a live daemon or its
        // event file (mirrors SessionRestoreReducer's restore path).
        var identities = LiveIdentities()
        for group in groups {
            for session in group.sessions {
                identities.sessions.insert(session.id)
                session.layout.forEachPane {
                    identities.terminalSessions.insert($0.terminalSessionID)
                    identities.panes.insert($0.id)
                }
                if let group = session.layout.firstDocumentGroup {
                    identities.panes.insert(group.id)
                    identities.panes.formUnion(group.entries.map(\.id))
                }
            }
        }
        return identities
    }
}

extension RecentlyClosedWorkspaceReducer {
    static func isWorthRecording(_ session: TerminalSession) -> Bool {
        if session.activeAgentKind != .shell {
            return true
        }
        if session.isTitleUserEdited || session.emoji != nil {
            return true
        }
        if session.unreadNotificationCount > 0 {
            return true
        }
        if session.layout.paneCount > 1 {
            return true
        }
        if session.layout.firstDocumentGroup != nil {
            return true
        }
        if session.panes.contains(where: { $0.executionPlan.remoteTarget != nil }) {
            return true
        }
        if hasMeaningfulWorkingDirectory(session.workingDirectory) {
            return true
        }
        return false
    }

    static func hasMeaningfulWorkingDirectory(_ cwd: String) -> Bool {
        let trimmed = cwd.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed == "~" {
            return false
        }
        // Canonical home: stored cwds are canonicalized at ingest, so
        // a raw NSHomeDirectory() compare would misclassify a home-directory
        // session as meaningful under a symlinked home.
        if trimmed == WorkingDirectoryValidator.canonicalHomeDirectory {
            return false
        }
        return true
    }

    static func reidentifiedLayout(
        _ layout: TerminalPaneLayout,
        indexHint: Int,
        legacyExecutionPlan: PaneExecutionPlan = .local,
        seenTerminalSessionIDs: inout Set<TerminalSessionID>,
        seenPaneIDs: inout Set<TerminalPane.ID>
    ) -> TerminalPaneLayout {
        switch layout {
        case .pane(let pane):
            return .pane(
                reidentifiedPane(
                    pane, indexHint: indexHint, legacyExecutionPlan: legacyExecutionPlan,
                    seenTerminalSessionIDs: &seenTerminalSessionIDs, seenPaneIDs: &seenPaneIDs
                ))
        case .split(let split):
            let first = reidentifiedLayout(
                split.first,
                indexHint: indexHint,
                legacyExecutionPlan: legacyExecutionPlan,
                seenTerminalSessionIDs: &seenTerminalSessionIDs,
                seenPaneIDs: &seenPaneIDs
            )
            let second = reidentifiedLayout(
                split.second,
                indexHint: indexHint,
                legacyExecutionPlan: legacyExecutionPlan,
                seenTerminalSessionIDs: &seenTerminalSessionIDs,
                seenPaneIDs: &seenPaneIDs
            )
            return .split(
                TerminalSplit(
                    id: UUID(),
                    orientation: split.orientation,
                    first: first,
                    second: second,
                    firstFraction: split.firstFraction,
                    preservesFraction: split.preservesFraction
                ))
        case .documentGroup(let group):
            var groupID = UUID()
            while !seenPaneIDs.insert(groupID).inserted { groupID = UUID() }
            let entries = group.entries.map { entry -> PaneTab in
                switch entry {
                case let .document(document):
                    var reminted = document.reminted()
                    while !seenPaneIDs.insert(reminted.id).inserted { reminted = document.reminted() }
                    return .document(reminted)
                case let .terminal(pane):
                    return .terminal(
                        reidentifiedPane(
                            pane, indexHint: indexHint, legacyExecutionPlan: legacyExecutionPlan,
                            seenTerminalSessionIDs: &seenTerminalSessionIDs, seenPaneIDs: &seenPaneIDs
                        ))
                }
            }
            return .documentGroup(group.reidentified(id: groupID, entries: entries))
        }
    }

    private static func availablePaneID(_ original: TerminalPane.ID, seen: inout Set<TerminalPane.ID>) -> TerminalPane.ID {
        if seen.insert(original).inserted { return original }
        var fresh = UUID()
        while !seen.insert(fresh).inserted { fresh = UUID() }
        return fresh
    }

    private static func reidentifiedPane(
        _ pane: TerminalPane,
        indexHint: Int,
        legacyExecutionPlan: PaneExecutionPlan,
        seenTerminalSessionIDs: inout Set<TerminalSessionID>,
        seenPaneIDs: inout Set<TerminalPane.ID>
    ) -> TerminalPane {
        // Keep the pane's own id so its agent runtime event file (keyed on
        // pane.id) reattaches; remint only if it collides with a live pane.
        let newID = availablePaneID(pane.id, seen: &seenPaneIDs)
        let preservedPaneID = newID == pane.id
        let sanitisedTitle = SessionStoreText.restoredTitle(
            pane.title,
            fallbackForAgent: pane.agentKind,
            index: indexHint
        )
        // Keep this pane's daemon identity so reopen reattaches to the
        // still-running daemon. Daemon identity is COUPLED to the
        // pane id: the daemon's inner agent is bound to the ORIGINAL pane.id
        // (its baked-in AWESOMUX_PANE_ID / event file), so it can only be
        // reattached if we kept that pane.id. If the pane.id had to be
        // reassigned — or the daemon id itself collides with a live pane —
        // reattaching would route the agent's events to whichever pane owns
        // the old id, so start a fresh daemon instead and drop the metadata
        // (mirrors SessionRestoreReducer's independent dedup, with the extra
        // pane-id coupling the agent event plane requires).
        let terminalSessionID: TerminalSessionID
        let terminalBackendMetadata: TerminalBackendMetadata
        let preservedDaemonIdentity: Bool
        let daemonIDWasSeen =
            !seenTerminalSessionIDs.insert(pane.terminalSessionID).inserted
        // Closing remote-owned panes always kills their disposable SSH carrier.
        if preservedPaneID, !daemonIDWasSeen, pane.executionPlan.remoteOwnedExecution == nil {
            terminalSessionID = pane.terminalSessionID
            terminalBackendMetadata = pane.isBrowser ? .empty : pane.terminalBackendMetadata
            preservedDaemonIdentity = !pane.isBrowser
        } else {
            terminalSessionID = SessionRestoreReducer.generateUniqueTerminalSessionID(
                avoiding: &seenTerminalSessionIDs
            )
            terminalBackendMetadata = .empty
            preservedDaemonIdentity = false
        }
        // Keep each split's agent kind and identifying color. As on launch,
        // unpin synthetic fallback titles so live updates can replace them.
        // Only the original daemon can still have a waiting agent. New
        // daemons start idle, and attention and unread counts never carry over.
        return TerminalPane(
            id: newID,
            terminalSessionID: terminalSessionID,
            terminalBackendMetadata: terminalBackendMetadata,
            title: sanitisedTitle,
            isTitleUserEdited: pane.isTitleUserEdited
                && !SessionStoreText.titleSanitizesToFallback(pane.title),
            workingDirectory: pane.workingDirectory,
            color: pane.color,
            agentKind: pane.agentKind,
            // Provenance survives reopen only when this pane can
            // reattach to the SAME agent process (kept daemon identity).
            // A reassigned id starts a fresh daemon whose events belong to
            // an unproven session, so its kind stays reclaimable.
            agentKindIsRuntimeEstablished:
                preservedDaemonIdentity
                && pane.agentKindIsRuntimeEstablished,
            agentExecutionState: preservedDaemonIdentity
                ? SessionRestoreReducer.restoredAgentExecutionState(
                    pane.agentExecutionState)
                : .idle,
            executionPlan: pane.hasExplicitExecutionPlan
                ? pane.executionPlan
                : legacyExecutionPlan,
            isBrowser: pane.isBrowser,
            browserOrigin: pane.browserOrigin
        )
    }
}
