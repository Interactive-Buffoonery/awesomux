import AwesoMuxBridgeProtocol
import Foundation

extension PaneLayoutReducer {
    struct RecycleResult: Sendable {
        var session: TerminalSession
        var discardedPaneID: TerminalPane.ID
    }

    /// How far apart two revisions of the same pane are, for the two decisions
    /// that have to agree about it: whether `updatePane` produced anything at
    /// all, and whether `SessionStore` publishes `groups` for it.
    enum PaneChangeKind: Sendable {
        case unchanged
        /// Only chrome text moved, so the write can route to the live-title
        /// channel instead of invalidating the app.
        case displayOnly
        /// A field with runtime behaviour behind it moved, so consumers that are
        /// not on the live-title channel have to be told.
        case durable
    }

    /// Use one classification for both the reducer and the publish decision.
    /// `TerminalPane ==` compares a render-only subset and misses live-title
    /// and connection-health changes. An omitted field can be dropped as
    /// unchanged or ride a title write without publishing `groups`. Cover new
    /// `updatePane` fields in `PaneChangeClassificationTests`.
    static func paneChangeKind(from old: TerminalPane, to new: TerminalPane) -> PaneChangeKind {
        if new.workingDirectory != old.workingDirectory
            || new.remoteHost != old.remoteHost
            || new.remoteSSHTarget != old.remoteSSHTarget
            || new.remoteFileContext != old.remoteFileContext
            || new.hasConsumedManagedSSHWorkspaceOffer != old.hasConsumedManagedSSHWorkspaceOffer
            || new.pendingRemoteSSHTarget != old.pendingRemoteSSHTarget
            || new.hasObservedPendingRemoteSSHProcess != old.hasObservedPendingRemoteSSHProcess
            || new.hasObservedRemoteSSHLogin != old.hasObservedRemoteSSHLogin
            || new.remoteWorkingDirectory != old.remoteWorkingDirectory
            || new.remoteConnectionHealth != old.remoteConnectionHealth
            || new.remoteForegroundLivenessSnapshot != old.remoteForegroundLivenessSnapshot
            || new.progressReport != old.progressReport
        {
            return .durable
        }
        if new.title != old.title || new.liveTerminalTitle != old.liveTerminalTitle {
            return .displayOnly
        }
        return .unchanged
    }

    /// Seeds a fresh pane from the live title, never a pinned custom title.
    static func freshPaneSeedTitle(from source: TerminalPane) -> String {
        if !source.isBrowser, let live = source.liveTerminalTitle, !live.isEmpty {
            return live
        }
        guard source.isBrowser || source.isTitleUserEdited else {
            return source.title
        }
        let basename = (source.workingDirectory as NSString).lastPathComponent
        return basename.isEmpty ? source.workingDirectory : basename
    }

    static func splitActivePane(
        in session: TerminalSession,
        orientation: TerminalSplitOrientation,
        now: Date,
        workingDirectory: String? = nil
    ) -> (session: TerminalSession, newPaneID: TerminalPane.ID)? {
        splitPane(
            in: session, anchor: nil, on: orientation == .vertical ? .right : .down, now: now,
            workingDirectory: workingDirectory)
    }

    static func splitPane(
        in session: TerminalSession,
        anchor: TerminalPane.ID?,
        on edge: PaneMoveEdge,
        now: Date,
        workingDirectory: String? = nil,
        preserveFocus: Bool = false,
        browserTarget: String? = nil
    ) -> (session: TerminalSession, newPaneID: TerminalPane.ID)? {
        var session = session
        guard let activePane = session.layout.pane(id: anchor ?? session.activePaneID),
            browserTarget == nil || !activePane.isBrowser
        else {
            return nil
        }

        let newPane = TerminalPane(
            title: browserTarget == nil
                ? workingDirectory.map { ($0 as NSString).lastPathComponent } ?? Self.freshPaneSeedTitle(from: activePane)
                : TerminalPane.browserTitle,
            workingDirectory: workingDirectory ?? activePane.workingDirectory,
            lastAgentStateChangeAt: now,
            executionPlan: activePane.isBrowser ? .local : activePane.executionPlan.forNewSibling(),
            isBrowser: browserTarget != nil,
            browserOrigin: browserTarget
        )

        // `.done` outranks `.idle`, so clear stale completion before adding a
        // fresh shell sibling. Live running/error states stay visible.
        var splitOffPane = activePane
        if splitOffPane.agentExecutionState == .done {
            splitOffPane.agentExecutionState = .idle
            splitOffPane.lastAgentStateChangeAt = now
        }

        let group = session.layout.firstDocumentGroup.flatMap { group -> DocumentGroup? in
            guard let index = group.entries.firstIndex(where: { $0.terminal?.id == activePane.id }) else { return nil }
            var group = group
            group.replaceEntry(at: index, with: .terminal(splitOffPane))
            return group
        }
        let source = group.map(TerminalPaneLayout.documentGroup) ?? .pane(splitOffPane)
        let replacement = TerminalPaneLayout.split(
            TerminalSplit(
                orientation: edge.orientation,
                first: edge.placesMovedPaneFirst ? .pane(newPane) : source,
                second: edge.placesMovedPaneFirst ? source : .pane(newPane)
            )
        )

        let updatedLayout: TerminalPaneLayout?
        if let group {
            updatedLayout = session.layout.replacingDocumentGroup(id: group.id, with: replacement)
        } else {
            updatedLayout = session.layout.replacingPane(id: activePane.id, with: replacement)
        }
        guard let layout = updatedLayout else { return nil }

        let releasingLonePaneTitle = preserveFocus && session.layout.paneCount == 1
        session.layout = layout.resizingAfterPaneCountChange(from: session.layout)
        if !preserveFocus { session.activePaneID = newPane.id }
        // Re-sync chrome for the transition out of the lone-pane carve-out: a
        // pinned lone pane owns the workspace title, but the moment it gains a
        // sibling the title must revert to the live-derived
        // name. Synchronize with whichever pane now owns focus.
        syncSessionChromeToActivePane(&session, releasingLonePaneTitle: releasingLonePaneTitle)
        return (session, newPane.id)
    }

    static func openTerminalTab(
        in session: TerminalSession,
        now: Date,
        local: Bool = false,
        isBrowser: Bool = false,
        sourcePaneID: TerminalPane.ID? = nil
    ) -> (session: TerminalSession, newPaneID: TerminalPane.ID)? {
        let active = session.layout.pane(id: sourcePaneID ?? session.activePaneID)
        guard let source = active?.isBrowser == false ? active : session.panes.first(where: { !$0.isBrowser }) ?? active else {
            return nil
        }
        guard !isBrowser || (!source.isBrowser && source.id == active?.id && source.executionPlan == .local && source.remoteHost == nil)
        else { return nil }
        let workingDirectory = local ? "~" : source.workingDirectory
        let pane = TerminalPane(
            title: isBrowser
                ? TerminalPane.browserTitle : (local ? (workingDirectory as NSString).lastPathComponent : freshPaneSeedTitle(from: source)),
            workingDirectory: workingDirectory,
            lastAgentStateChangeAt: now,
            executionPlan: local || source.isBrowser ? .local : source.executionPlan.forNewSibling(),
            isBrowser: isBrowser
        )
        var session = session
        if var group = session.layout.firstDocumentGroup {
            group.entries.append(.terminal(pane))
            group.selectedTabID = pane.id
            group.browserSourcePaneID = nil
            guard let layout = session.layout.replacingDocumentGroup(id: group.id, with: group) else { return nil }
            session.layout = layout
        } else {
            let group = DocumentGroup(entries: [.terminal(pane)], selectedTabID: pane.id)
            let split = TerminalPaneLayout.split(
                TerminalSplit(orientation: .vertical, first: .pane(source), second: .documentGroup(group), firstFraction: 0.6)
            )
            guard let layout = session.layout.replacingPane(id: source.id, with: split) else { return nil }
            session.layout = layout
        }
        session.activePaneID = pane.id
        syncSessionChromeToActivePane(&session)
        return (session, pane.id)
    }

    static func openFileBrowser(in session: TerminalSession) -> TerminalSession? {
        guard session.layout.firstDocumentGroup == nil,
            let activePane = session.activePane,
            ExecutionContext(plan: activePane.executionPlan)
                .capability(.inspectLocalFilesystem).isAllowed
        else {
            return nil
        }
        var session = session
        session.layout = .split(
            TerminalSplit(
                orientation: .vertical,
                first: session.layout,
                second: .documentGroup(DocumentGroup(browsingFrom: activePane.id)),
                firstFraction: 0.6
            ))
        return session
    }

    static func closeFileBrowser(in session: TerminalSession) -> TerminalSession? {
        guard let group = session.layout.firstDocumentGroup,
            group.isBrowserOnly,
            let layout = session.layout.removingDocumentGroup(id: group.id)
        else {
            return nil
        }
        var session = session
        applyDocumentLayout(layout, in: &session)
        return session
    }
}
