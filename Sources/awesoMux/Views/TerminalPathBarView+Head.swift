import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension TerminalPathBarView {
    /// The DISPLAYED workspace title — the live one where a channel supplied it.
    ///
    /// `nonisolated` because `renderKey` feeds `Equatable.==`, which is not
    /// main-actor; it reads only value types, so there is nothing to isolate.
    nonisolated var displayedWorkspaceTitle: String {
        liveTitles.workspaceTitle(for: session)
    }

    /// The DISPLAYED title of the ACTIVE pane only.
    ///
    /// Deliberately not a fold over every pane: a background pane's spinner must
    /// not move this bar's inputs (issue #311). It is also the load-bearing half
    /// of INT-523 — an in-place `git checkout` leaves the cwd alone and moves
    /// only the prompt-embedded title of the pane the user typed in, which is
    /// this one.
    /// `nonisolated` for the same reason as `displayedWorkspaceTitle`.
    nonisolated var displayedActivePaneTitle: String {
        guard let pane = session.activePane else { return displayedWorkspaceTitle }
        return liveTitles.paneTitle(for: pane)
    }

    /// The resolved cwd/pane must still own this model before a watch can start.
    var headWatchURL: URL? {
        guard model.remoteHost == nil,
            session.activePane?.remotePresentationHost == nil,
            lastResolveInputs?.activePaneID == session.activePane?.id,
            lastResolveInputs?.workingDirectory == (session.activePane?.workingDirectory ?? session.workingDirectory)
        else { return nil }
        return model.gitHeadURL
    }

    struct HeadWatchKey: Equatable {
        var presentation: MenuDismissKey
        var url: URL?
    }

    struct HeadStatusKey: Equatable {
        var presentation: MenuDismissKey
        var url: URL?
        var revision: UInt64
    }

    var headStatusKey: HeadStatusKey {
        HeadStatusKey(presentation: menuDismissKey, url: headWatchURL, revision: headRevision)
    }

    @MainActor
    func refreshHeadGitStatus(key: HeadStatusKey) async {
        guard key.url != nil, let repoRoot = model.validatedRepoRootPath else { return }
        let branch = model.gitBranch
        // Keep local status off the watch loop and leave network lookups on their existing triggers.
        let status = await GitStatusResolver.shared.status(repoRoot: repoRoot, branch: branch ?? "")
        guard !Task.isCancelled, key == headStatusKey,
            model.validatedRepoRootPath == repoRoot, PathBarForgeBadgeKey.sameRef(model.gitBranch, branch)
        else { return }
        model.gitStatus = status
    }

    // The watcher retries an absent HEAD for ~200 ms; a longer absence recovers only
    // through an existing title/focus/cwd resolve, with no periodic polling.
    @MainActor
    func watchHead(url: URL, session: TerminalSession) async {
        let events = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let watcher = DocumentFileWatcher(url: url) {
            if case .terminated = events.continuation.yield(()) { return }
            self.headReadRevision &+= 1
        }
        watcher.start()
        defer {
            watcher.stop()
            events.continuation.finish()
        }
        await withTaskCancellationHandler {
            // Reconcile the read/arm gap, including a checkout before mounting.
            events.continuation.yield(())
            for await _ in events.stream {
                let revision = headReadRevision
                let resolved = await Task.detached(priority: .utility) {
                    TerminalPathBarModel.make(session: session)
                }.value
                guard !Task.isCancelled else { return }
                guard revision == headReadRevision, headWatchURL == url,
                    resolved.gitHeadURL == url, model.repoRootPath == resolved.repoRootPath
                else { continue }
                // Even an unchanged branch supersedes older filesystem observations.
                headReadRevision &+= 1
                if !PathBarForgeBadgeKey.sameRef(model.gitBranch, resolved.gitBranch) || model.branch != resolved.branch {
                    // Only a branch change invalidates ordinary model/chip work.
                    headRevision &+= 1
                    model.branch = resolved.branch
                    model.gitBranch = resolved.gitBranch
                    displayedPullRequestMatch = nil
                    model.pullRequest = nil
                    model.gitStatus = nil
                    model.ciStatus = nil
                }
            }
        } onCancel: {
            // Finishing synchronously suppresses old callbacks during a slow read.
            events.continuation.finish()
            Task { @MainActor in watcher.stop() }
        }
    }

    var resolveKey: ResolveKey {
        let pane = session.activePane
        // Live titles, not the struct's. A display-only OSC title write doesn't
        // publish `groups`, so `session` here can carry a title minutes old.
        // Title-driven resolution remains a fallback and updates display inputs;
        // the independent HEAD watch catches checkouts during continuous churn.
        return ResolveKey(
            activePaneID: pane?.id,
            workingDirectory: pane?.workingDirectory ?? session.workingDirectory,
            paneTitle: displayedActivePaneTitle,
            fallbackProject: displayedWorkspaceTitle,
            isActive: isWindowActive,
            executionPlan: pane?.executionPlan ?? .local,
            remoteHost: pane?.remotePresentationHost,
            remoteWorkingDirectory: pane?.remoteWorkingDirectory,
            remoteConnectionHealth: pane?.remoteConnectionHealth ?? .active
        )
    }

    /// Inputs whose change invalidates an open foldout (pane switch, workspace
    /// switch, remote flip). Title churn is deliberately excluded — an agent TUI
    /// retitles many times a second and must not flicker the menu closed.
    var menuDismissKey: MenuDismissKey {
        MenuDismissKey(
            activePaneID: session.activePane?.id,
            remoteHost: session.activePane?.remotePresentationHost,
            workingDirectory: session.activePane?.workingDirectory ?? session.workingDirectory
        )
    }

    /// Key for the bridge-pane cwd poll task.
    ///
    /// Deliberately omits `workingDirectory`: for a bridge pane that is always
    /// the stale OSC-7 value, so including it would cause the poll to restart on
    /// every write-back, spinning forever. That is the only field whose churn is
    /// self-inflicted; everything the task body *captures* has to be here.
    ///
    /// It therefore includes the establishment flag and the AMX session id. A
    /// normal surface renders first with `.empty` metadata and only publishes
    /// `established` after spawning, so `empty → established` is the ONLY moment
    /// the poll can legitimately begin — and a key that cannot see it leaves the
    /// task never re-created and the poll never started.
    ///
    /// The falling edge (`established → empty`, e.g. a daemon that fell back to a
    /// local shell) now also re-creates the task, which immediately fails the
    /// start guard and returns. That replaces the in-loop re-check's ≤4 s
    /// detection with an immediate teardown; the in-loop re-check stays as the
    /// backstop for a session that dies WITHOUT the store being told, where no
    /// key field moves at all.
    /// Not `private` so the render-gate tests can assert it directly: this key is
    /// only reachable through `body`, which the `.equatable()` gate can suppress,
    /// so "the key is right" and "the key is reached" are separate claims.
    var bridgePollKey: BridgePollKey {
        let pane = session.activePane
        return BridgePollKey(
            activePaneID: pane?.id,
            terminalSessionID: pane?.terminalSessionID,
            isBridgeEstablished: pane?.terminalBackendMetadata
                == AmxBackend.establishedSessionMetadata,
            isCommandBridgeEnabled: isCommandBridgeEnabled,
            isActive: isWindowActive,
            executionPlan: pane?.executionPlan ?? .local,
            remoteHost: pane?.remoteHost
        )
    }

    /// `↑N ↓M` suffix for the branch chip, omitting whichever side is zero; nil
    /// when in sync (or no upstream), so the hint self-suppresses.
    var aheadBehindHint: String? {
        guard let status = model.gitStatus, status.ahead > 0 || status.behind > 0 else {
            return nil
        }
        // Cap the displayed magnitude (a just-fetched branch can be thousands
        // behind) so the chip can't blow out the chrome — matching the dirty
        // chip's `+999+` cap. The spoken label below keeps the exact counts.
        func capped(_ count: Int) -> String { count > 999 ? "999+" : "\(count)" }
        var parts: [String] = []
        if status.ahead > 0 { parts.append("↑\(capped(status.ahead))") }
        if status.behind > 0 { parts.append("↓\(capped(status.behind))") }
        return parts.joined(separator: " ")
    }

    /// Spoken counterpart to `aheadBehindHint` (arrows read poorly under VoiceOver).
    var aheadBehindAccessibility: String? {
        guard let status = model.gitStatus, status.ahead > 0 || status.behind > 0 else {
            return nil
        }
        var parts: [String] = []
        if status.ahead > 0 { parts.append("\(status.ahead) ahead") }
        if status.behind > 0 { parts.append("\(status.behind) behind") }
        return parts.joined(separator: ", ")
    }

    var canOpenInIDE: Bool {
        isOpenInIDEEnabled
            && ExecutionContext(plan: model.executionPlan)
                .capability(.inspectLocalFilesystem).isAllowed
            && model.revealURL != nil
    }
}
