import AwesoMuxBridgeProtocol
import Foundation

extension PaneLayoutReducer {
    static func recordRecentTerminalLink(
        in session: TerminalSession,
        paneID: TerminalPane.ID,
        value: String
    ) -> TerminalSession? {
        guard var pane = session.layout.pane(id: paneID), pane.recentLinks.record(value) else {
            return nil
        }
        var session = session
        guard let layout = session.layout.replacingPane(id: paneID, with: .pane(pane)) else {
            return nil
        }
        session.layout = layout
        return session
    }

    /// Pins a user/programmatic custom title on a pane and freezes it against
    /// the live terminal title. Returns nil if the pane is absent or the title
    /// sanitizes to empty (callers treat empty as "reset" via `resetPaneTitle`).
    ///
    /// Calls `syncSessionChromeToActivePane` when the renamed pane is active so
    /// the workspace title refreshes immediately. In a split, sync reads the
    /// pane's `liveTerminalTitle`, never its custom `title`, so the custom name
    /// can't leak into the workspace title (pane titles stay independent of
    /// the workspace title). On a LONE pane the pin deliberately becomes the
    /// workspace title — see the lone-pane carve-out in sync.
    static func renamePane(
        in session: TerminalSession,
        paneID: TerminalPane.ID,
        title: String
    ) -> TerminalSession? {
        let sanitized = SessionStoreText.sanitizedTitle(title)
        guard !sanitized.isEmpty,
            var pane = session.layout.pane(id: paneID)
        else {
            return nil
        }

        pane.title = sanitized
        pane.isTitleUserEdited = true

        var session = session
        guard let layout = session.layout.replacingPane(id: paneID, with: .pane(pane)) else {
            return nil
        }
        session.layout = layout
        if session.activePaneID == paneID {
            syncSessionChromeToActivePane(&session)
        }
        return session
    }

    /// Unpins a custom pane title and re-adopts the live title when available.
    static func resetPaneTitle(
        in session: TerminalSession,
        paneID: TerminalPane.ID
    ) -> TerminalSession? {
        guard var pane = session.layout.pane(id: paneID),
            pane.isTitleUserEdited
        else {
            return nil
        }

        pane.isTitleUserEdited = false
        if let live = pane.liveTerminalTitle, !live.isEmpty {
            pane.title = live
        } else {
            let basename = (pane.workingDirectory as NSString).lastPathComponent
            pane.title = basename.isEmpty ? pane.workingDirectory : basename
        }

        var session = session
        guard let layout = session.layout.replacingPane(id: paneID, with: .pane(pane)) else {
            return nil
        }
        session.layout = layout
        if session.activePaneID == paneID {
            syncSessionChromeToActivePane(&session)
        }
        return session
    }

    /// Clears stale agent chrome without touching pane title, cwd, or color.
    static func resetPaneAgentChromeToShell(
        in session: TerminalSession,
        paneID: TerminalPane.ID
    ) -> TerminalSession? {
        guard var pane = session.layout.pane(id: paneID) else {
            return nil
        }

        pane.remoteFileContext = nil
        pane.agentKind = .shell
        pane.agentKindIsRuntimeEstablished = false
        pane.agentExecutionState = AgentKind.shell.initialSessionState.executionState ?? .idle
        pane.attentionReason = nil
        pane.progressReport = nil

        var session = session
        guard let layout = session.layout.replacingPane(id: paneID, with: .pane(pane)) else {
            return nil
        }
        session.layout = layout
        return session
    }

    static func setPaneColor(
        in session: TerminalSession,
        paneID: TerminalPane.ID,
        color: PaneColor?
    ) -> TerminalSession? {
        guard var pane = session.layout.pane(id: paneID), pane.color != color else {
            return nil
        }
        pane.color = color
        var session = session
        guard let layout = session.layout.replacingPane(id: paneID, with: .pane(pane)) else {
            return nil
        }
        session.layout = layout
        return session
    }

    static func syncSessionChromeToActivePane(_ session: inout TerminalSession, releasingLonePaneTitle: Bool = false) {
        guard let activePane = session.activePane else {
            return
        }

        // A user-renamed workspace wins. Otherwise follow the active pane's
        // live title. A lone pane has no title bar, so only the workspace bar
        // can show its pinned title, including agent renames.
        if !session.isTitleUserEdited, !activePane.isBrowser {
            if session.layout.paneCount == 1, activePane.isTitleUserEdited {
                session.title = activePane.title
            } else if let live = activePane.liveTerminalTitle {
                session.title = live
            } else if !activePane.isTitleUserEdited {
                session.title = activePane.title
            } else if releasingLonePaneTitle {
                session.title = freshPaneSeedTitle(from: activePane)
            }
        }
        session.workingDirectory = activePane.workingDirectory
    }

    static func noteSubmittedCommand(
        in session: TerminalSession,
        paneID: TerminalPane.ID,
        command: String,
        submittedFromLocalShell: Bool = false
    ) -> TerminalSession? {
        var session = session
        guard var pane = session.layout.pane(id: paneID) else {
            return nil
        }

        let mayReplaceRuntimeObservation =
            submittedFromLocalShell && pane.executionPlan == .local
            && !pane.hasObservedPendingRemoteSSHProcess
            && pane.remoteHost == nil
            && pane.remoteSSHTarget == nil
            && !pane.hasConsumedManagedSSHWorkspaceOffer
        let hadRuntimeObservation =
            pane.remoteHost != nil
            || pane.remoteSSHTarget != nil
            || pane.pendingRemoteSSHTarget != nil
            || pane.hasConsumedManagedSSHWorkspaceOffer
        let hadFileContext = pane.remoteFileContext != nil
        if mayReplaceRuntimeObservation {
            clearRemoteObservation(&pane, command: command, hadRuntimeObservation: hadRuntimeObservation)
        }
        guard RemoteSSHCommandTarget.isSSHCommand(command) else {
            guard mayReplaceRuntimeObservation, hadRuntimeObservation,
                let layout = session.layout.replacingPane(id: paneID, with: .pane(pane))
            else { return nil }
            session.layout = layout
            return session
        }
        let target = RemoteSSHCommandTarget.parseManagedWorkspaceOffer(command)
        guard
            mayReplaceRuntimeObservation
                || (pane.remoteHost == nil && pane.pendingRemoteSSHTarget == nil)
        else { return nil }
        guard target != nil else {
            guard mayReplaceRuntimeObservation, hadRuntimeObservation || hadFileContext,
                let layout = session.layout.replacingPane(id: paneID, with: .pane(pane))
            else {
                return nil
            }
            session.layout = layout
            return session
        }
        pane.pendingRemoteSSHTarget = target
        pane.hasObservedPendingRemoteSSHProcess = false
        pane.hasObservedRemoteSSHLogin = false

        guard let layout = session.layout.replacingPane(id: paneID, with: .pane(pane)) else {
            return nil
        }
        session.layout = layout
        return session
    }

    private static func clearRemoteObservation(_ pane: inout TerminalPane, command: String, hadRuntimeObservation: Bool) {
        if hadRuntimeObservation || RemoteSSHCommandTarget.isSSHCommand(command) {
            pane.remoteFileContext = nil
        }
        pane.remoteHost = nil
        pane.remoteSSHTarget = nil
        pane.pendingRemoteSSHTarget = nil
        pane.hasObservedPendingRemoteSSHProcess = false
        pane.hasObservedRemoteSSHLogin = false
        pane.hasConsumedManagedSSHWorkspaceOffer = false
        pane.remoteWorkingDirectory = nil
        pane.remoteConnectionHealth = .active
        pane.remoteForegroundLivenessSnapshot = nil
    }
}
