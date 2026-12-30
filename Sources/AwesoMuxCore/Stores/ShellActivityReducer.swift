import AwesoMuxBridgeProtocol
import Foundation

struct ShellActivityReducer: Sendable {
    struct DebounceState: Sendable {
        var pendingActivity: ShellActivity?
        var pendingSince: Date?
    }

    // Per-pane debounce state: a split with two shells debounces
    // each independently, so one busy shell never forces its idle sibling busy.
    var debounceStateByPaneID: [TerminalPane.ID: DebounceState] = [:]
    var promptSeenPaneIDs: Set<TerminalPane.ID> = []

    /// `didChange` reports whether any pane's `shellActivity` was actually
    /// rewritten. Callers MUST gate the observed-store write on it: passing the
    /// store's `@Observable` array as `inout` fires observation on every call
    /// (inout copies back on return regardless of mutation), so an unconditional
    /// `reducer.update(&store)` re-renders the whole sidebar on every idle sample.
    /// Run the reducer on a local copy and only publish when `didChange`.
    mutating func update(
        snapshots: [ShellActivitySnapshot],
        groups: inout [SessionGroup],
        now: Date
    ) -> (hasPendingDebounce: Bool, didChange: Bool) {
        for snapshot in snapshots where !snapshot.isBusy {
            promptSeenPaneIDs.insert(snapshot.paneID)
        }

        // Prompt markers are trusted per pane only after that pane has reported
        // an idle prompt once; the first busy sample after spawn can be noise.
        let busyByPaneID = snapshots.reduce(
            into: [TerminalPane.ID: Bool]()
        ) { busy, snapshot in
            let paneContributesBusy =
                snapshot.isBusy
                && promptSeenPaneIDs.contains(snapshot.paneID)
            busy[snapshot.paneID, default: false] =
                busy[snapshot.paneID, default: false] || paneContributesBusy
        }
        return update(busyByPaneID: busyByPaneID, groups: &groups, now: now)
    }

    mutating func update(
        busyByPaneID: [TerminalPane.ID: Bool],
        groups: inout [SessionGroup],
        now: Date
    ) -> (hasPendingDebounce: Bool, didChange: Bool) {
        var hasPendingDebounce = false
        var didChange = false
        // Compute each pane's target activity (mutates debounce state),
        // separate from the layout mutation so the two don't overlap-access.
        var targetActivityByPaneID: [TerminalPane.ID: ShellActivity] = [:]
        for group in groups {
            for session in group.sessions {
                session.layout.forEachPane { pane in
                    guard pane.agentKind == .shell else {
                        debounceStateByPaneID[pane.id] = nil
                        targetActivityByPaneID[pane.id] = .idle
                        return
                    }

                    let rawActivity: ShellActivity =
                        busyByPaneID[pane.id] == true
                        ? .busy
                        : .idle
                    targetActivityByPaneID[pane.id] = debouncedShellActivity(
                        current: pane.shellActivity,
                        raw: rawActivity,
                        paneID: pane.id,
                        now: now
                    )
                    hasPendingDebounce =
                        hasPendingDebounce
                        || debounceStateByPaneID[pane.id]?.pendingActivity != nil
                }
            }
        }

        // Check activity directly before rebuilding or publishing a layout.
        // TerminalPane equality excludes shellActivity.
        for groupIndex in groups.indices {
            for sessionIndex in groups[groupIndex].sessions.indices {
                let layout = groups[groupIndex].sessions[sessionIndex].layout
                guard
                    layout.contains(where: { pane in
                        let target = targetActivityByPaneID[pane.id] ?? pane.shellActivity
                        return target != pane.shellActivity
                    })
                else { continue }

                groups[groupIndex].sessions[sessionIndex].layout = layout.mappingPanes { pane in
                    guard let target = targetActivityByPaneID[pane.id], pane.shellActivity != target else {
                        return pane
                    }
                    var pane = pane
                    pane.shellActivity = target
                    return pane
                }
                didChange = true
            }
        }

        return (hasPendingDebounce, didChange)
    }

    mutating func removeDebounce(paneID: TerminalPane.ID) {
        debounceStateByPaneID[paneID] = nil
    }

    mutating func removePromptSeen(paneID: TerminalPane.ID) {
        promptSeenPaneIDs.remove(paneID)
    }

    mutating func prune(livePaneIDs: Set<TerminalPane.ID>) {
        debounceStateByPaneID =
            debounceStateByPaneID
            .filter { livePaneIDs.contains($0.key) }
        promptSeenPaneIDs =
            promptSeenPaneIDs
            .filter { livePaneIDs.contains($0) }
    }

    private mutating func debouncedShellActivity(
        current: ShellActivity,
        raw: ShellActivity,
        paneID: TerminalPane.ID,
        now: Date
    ) -> ShellActivity {
        if raw == current {
            debounceStateByPaneID[paneID] = nil
            return current
        }

        let interval =
            raw == .busy
            ? SessionStore.shellActivityBusyDebounceInterval
            : SessionStore.shellActivityIdleDebounceInterval
        var state = debounceStateByPaneID[
            paneID,
            default: DebounceState()
        ]
        if state.pendingActivity != raw {
            state.pendingActivity = raw
            state.pendingSince = now
            debounceStateByPaneID[paneID] = state
            return current
        }

        guard let pendingSince = state.pendingSince,
            now.timeIntervalSince(pendingSince) >= interval
        else {
            debounceStateByPaneID[paneID] = state
            return current
        }

        debounceStateByPaneID[paneID] = nil
        return raw
    }
}
