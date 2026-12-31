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

    struct SeenIDs {
        var sessionIDs = Set<TerminalSession.ID>()
        var splitIDs = Set<TerminalSplit.ID>()
        var paneIDs = Set<TerminalPane.ID>()
        var terminalSessionIDs = Set<TerminalSessionID>()

        mutating func sessionID(
            for original: TerminalSession.ID, sanitizationSummary: inout SessionRestoreSanitizationSummary
        ) -> TerminalSession.ID {
            guard !sessionIDs.insert(original).inserted else { return original }
            sanitizationSummary.idReassignments += 1
            return UUID()
        }
    }

    static func restoredComponents(
        from snapshot: SessionSnapshot,
        now: Date = Date()
    ) -> RestoredSessionComponents {
        var sanitizationSummary = SessionRestoreSanitizationSummary(
            droppedDocumentTabs: snapshot.droppedDocumentTabCountDuringDecoding
        )

        let restoredGroups = restoreGroups(from: snapshot, sanitizationSummary: &sanitizationSummary)
        var groups = mergeGroups(restoredGroups, sanitizationSummary: &sanitizationSummary)
        reassignDuplicateGroupIDs(
            in: &groups,
            sanitizationSummary: &sanitizationSummary
        )

        removeAmbiguousOrigins(in: &groups, from: snapshot)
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

    private static func restoreGroups(
        from snapshot: SessionSnapshot, sanitizationSummary: inout SessionRestoreSanitizationSummary
    ) -> [SessionGroup] {
        var seen = SeenIDs()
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
                    seen: &seen,
                    sanitizationSummary: &sanitizationSummary
                )
            }
            restoredGroups.append(restoredGroup)
        }
        return restoredGroups
    }

    private static func mergeGroups(
        _ restoredGroups: [SessionGroup], sanitizationSummary: inout SessionRestoreSanitizationSummary
    ) -> [SessionGroup] {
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
        return mergedGroups
    }

    private static func removeAmbiguousOrigins(in groups: inout [SessionGroup], from snapshot: SessionSnapshot) {
        let incomingSessionIDCounts = Dictionary(
            snapshot.groups.flatMap(\.sessions).map { ($0.id, 1) },
            uniquingKeysWith: +
        )
        let duplicatedIncomingSessionIDs = Set(
            incomingSessionIDCounts.compactMap { id, count in count > 1 ? id : nil }
        )
        // Two namespaces, matching the repair domains below: splits are
        // deduped via `splitIDs`; panes, document groups, and document
        // tabs share `paneIDs`.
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
}
