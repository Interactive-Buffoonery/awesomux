import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import DesignSystem
import SwiftUI

struct TerminalPathBarView: View {
    let session: TerminalSession
    /// Types text into the session's active pane (no trailing newline). Supplied
    /// by `SessionDetailView`, which holds the `GhosttyRuntime`. Used for local
    /// branch checkout from the branch list.
    var sendTextToActivePane: (String) -> Void = { _ in }
    /// Supplied by `SessionDetailView` so the bridge-cwd poll can write back
    /// fresh paths. Defaults to nil so existing callers (tests, previews) compile
    /// unchanged.
    var sessionStore: SessionStore?
    /// Mirrors `appSettingsStore.terminal.value.commandBridgeEnabled` at the call
    /// site. Passed explicitly so this view stays environment-free and testable.
    var isCommandBridgeEnabled: Bool = false
    /// Requests that the active local workspace root open in a user-selected IDE.
    var openInIDE: (() -> Void)?
    var openInIDEWithApp: ((URL, InstalledIDE) -> Void)?
    var isOpenInIDEEnabled = false
    var idePriority: [String] = []
    /// Window-active state, snapshotted by the ungated mount site instead of read
    /// from `@Environment` here: this view sits behind `.equatable()`, and an
    /// environment read made inside a gated view stales behind the gate (PR #428)
    /// — which would silently drop the re-resolve that catches a `git checkout`
    /// made while the window was in the background.
    var isWindowActive: Bool = true
    /// Same `.equatable()` treatment for the accent the branch / open-target
    /// foldouts tint themselves with.
    var accent: AwAccent = .peach
    /// The workspace's CURRENT titles, snapshotted by the enclosing
    /// `LiveTitleScope`. A display-only OSC title write updates store storage
    /// without publishing `groups` (issue #311), so `session` here can carry a
    /// title minutes old. Live HEAD watching separately keeps the branch current.
    var liveTitles: LiveTitles = .unavailable
    @Binding var presentedMenu: PathBarMenu?

    // The render key feeds nonisolated equality. Read the binding directly
    // because SwiftUI isolates the synthesized accessor to the main actor.
    nonisolated var presentedMenuForComparison: PathBarMenu? { _presentedMenu.wrappedValue }

    @State var model: TerminalPathBarModel = .placeholder
    @State var installedIDEs: [InstalledIDE] = []
    @State var ideTargetURLForOpenMenu: URL?
    @State var revealURLForOpenMenu: URL?
    @State var copyPathForOpenMenu: String?
    @State private var hasResolved = false
    @State var isForgeAppActive = NSApp.isActive
    @State var forgeRefreshRevision: UInt64 = 0
    @State var requestedForgeKey: PathBarForgeBadgeKey?
    @State var forgeIdentityRevision: UInt64 = 0
    @State var forgeTargets: [ForgeRepository] = []
    @State var forgeRefreshProblem: String?
    @State var lastAutomaticForgeAttempt: (key: PathBarForgeBadgeKey, time: ContinuousClock.Instant)?
    @State var displayedPullRequestMatch: ForgePullRequestMatch?
    @State var displayedForgeBadgeKey: PathBarForgeBadgeKey?
    @State var headRevision: UInt64 = 0
    @State var headReadRevision: UInt64 = 0
    /// The active pane the current `model` was built for. Used to re-seed the cheap
    /// preview on a pane SWITCH (vs same-pane title churn), so a switch never paints
    /// the previous pane's stale path/branch/chips while `make()` resolves.
    @State private var resolvedPaneID: TerminalPane.ID?
    /// The make()-affecting inputs (cwd / pane / remote / focus) of the last resolve.
    /// Lets the resolve task tell a substantive re-fire from title-only churn so the
    /// latter is debounced instead of re-walking the repo on every OSC title tick
    /// (INT-523). nil until the first resolve completes.
    @State var lastResolveInputs: TerminalPathBarResolvePolicy.ResolveInputs?
    /// Open-time SNAPSHOT of the branch menu's contents — see `toggleBranchMenu()`.
    @State var branchesForMenu: [String]?
    @State var currentBranchForMenu: String?
    @State var branchMenuLoad = BranchMenuLoadState()
    /// Escape-key monitor, active only while a foldout is presented — see the
    /// `.onChange(of: presentedMenu)` handler for why this exists instead of
    /// `.onExitCommand`, and the class itself for the deinit backstop that a
    /// raw `Any?` token could not provide.
    @State var escapeMonitor = PathBarMenuEscapeMonitor()

    var body: some View {
        content
            .onChange(of: PathBarExecutionAnnouncementState(pane: session.activePane)) {
                previous, current in
                guard
                    let message = PathBarExecutionAnnouncement.message(
                        from: previous,
                        to: current
                    )
                else { return }
                TerminalAccessibilityAnnouncer.announce(message)
            }
            // The model walks the filesystem and reads git state. That work must
            // never run on the render path (it would beachball under a chatty
            // PTY on a slow/network volume), so it runs in a detached task keyed
            // on `resolveKey` (cwd + title + pane + remote + window active state).
            // Local HEAD changes have their own title-independent vnode watch.
            // Title-only walks remain debounced to avoid agent spinner churn.
            // Remote OSC 7 survives in the daemon even when the local
            // Ghostty surface refuses its host. Never query the local ssh cwd
            // while remote presentation is active: writing it clears the badge.
            .task(id: bridgePollKey) {
                guard isWindowActive, let pane = session.activePane,
                    pane.terminalBackendMetadata == AmxBackend.establishedSessionMetadata,
                    pane.executionPlan.remoteTarget != nil
                        || (pane.executionPlan == .local && pane.remoteHost != nil)
                        || BridgeCwdRefreshPolicy.shouldRefreshCwdFromAmx(
                            bridgeEnabled: isCommandBridgeEnabled, isBridgePane: true
                        )
                else { return }
                let terminalID = pane.terminalSessionID
                let paneID = pane.id
                let workspaceID = session.id
                while !Task.isCancelled {
                    guard let liveSession = sessionStore?.session(id: workspaceID),
                        sessionStore?.selectedSessionID == workspaceID,
                        liveSession.activePaneID == paneID,
                        let livePane = liveSession.layout.pane(id: paneID),
                        livePane.terminalSessionID == terminalID,
                        livePane.terminalBackendMetadata == AmxBackend.establishedSessionMetadata
                    else { break }
                    if livePane.executionPlan.remoteTarget != nil
                        || (livePane.executionPlan == .local && livePane.remoteHost != nil)
                    {
                        if let raw = await AmxBackend.reportedCwd(terminalID), !Task.isCancelled,
                            sessionStore?.selectedSessionID == workspaceID,
                            let currentSession = sessionStore?.session(id: workspaceID),
                            currentSession.activePaneID == paneID,
                            let current = currentSession.layout.pane(id: paneID),
                            current.terminalSessionID == terminalID,
                            current.terminalBackendMetadata == AmxBackend.establishedSessionMetadata
                        {
                            // The daemon retains the last OSC 7 report; it has no
                            // timestamp or generation proving this SSH connection.
                            if livePane.executionPlan.remoteTarget != nil {
                                sessionStore?.updateManagedRemoteWorkingDirectory(
                                    sessionID: workspaceID, originatingPane: livePane,
                                    reportedDirectory: raw
                                )
                            } else if let host = livePane.remoteHost {
                                sessionStore?.updateObservedRemoteWorkingDirectory(
                                    sessionID: workspaceID, paneID: paneID,
                                    terminalSessionID: terminalID, expectedHost: host,
                                    reportedDirectory: raw
                                )
                            }
                        }
                    } else if livePane.remotePresentationHost == nil,
                        BridgeCwdRefreshPolicy.shouldRefreshCwdFromAmx(
                            bridgeEnabled: isCommandBridgeEnabled, isBridgePane: true
                        ),
                        let queried = await AmxBackend.queryCwd(terminalID), !Task.isCancelled,
                        sessionStore?.selectedSessionID == workspaceID,
                        sessionStore?.session(id: workspaceID)?.activePaneID == paneID,
                        let current = sessionStore?.session(id: workspaceID)?.layout.pane(id: paneID),
                        current.terminalSessionID == terminalID, current.remotePresentationHost == nil,
                        let newCwd = BridgeCwdRefreshPolicy.cwdUpdate(current: current.workingDirectory, queried: queried)
                    {
                        sessionStore?.updatePane(sessionID: workspaceID, paneID: paneID, workingDirectory: newCwd)
                    }
                    try? await Task.sleep(for: .seconds(4))
                }
            }
            .task(id: HeadWatchKey(presentation: menuDismissKey, url: headWatchURL)) {
                guard let url = headWatchURL else { return }
                await watchHead(url: url, session: session)
            }
            .task(id: headStatusKey) {
                await refreshHeadGitStatus(key: headStatusKey)
            }
            .alert(
                "Couldn’t Refresh Repository",
                isPresented: Binding(
                    get: { forgeRefreshProblem != nil },
                    set: { if !$0 { forgeRefreshProblem = nil } }
                )
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(forgeRefreshProblem ?? "")
            }
            .task(id: forgeBadgeTaskKey) {
                let key = forgeBadgeTaskKey
                guard let source = key.source else { return }
                let explicit = requestedForgeKey == source
                requestedForgeKey = nil
                await refreshForgeBadges(key: source, intent: explicit ? .explicit : .automatic)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                isForgeAppActive = true
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                isForgeAppActive = false
            }
            .onReceive(NotificationCenter.default.publisher(for: ForgeClient.identityDidChange)) { notification in
                guard notification.object as? UUID == forgeTargets.first?.profile.id else { return }
                forgeIdentityRevision &+= 1
                displayedForgeBadgeKey = nil
                displayedPullRequestMatch = nil
                model.pullRequest = nil
                model.ciStatus = nil
            }
            .task(id: resolveKey) {
                let activePane = session.activePane
                let activePaneID = activePane?.id
                let activeHost = activePane?.remotePresentationHost
                let activeExecutionPlan = activePane?.executionPlan ?? .local
                let activeHealth = activePane?.remoteConnectionHealth ?? .active
                let preview = TerminalPathBarModel.preview(session: session)
                let remotePresentationChanged =
                    model.remoteHost != preview.remoteHost
                    || (activeHost != nil
                        && (model.project != preview.project
                            || model.path != preview.path
                            || model.copyPath != preview.copyPath))
                // Re-seed the cheap preview on first paint AND on a pane SWITCH (a
                // different active pane), so a switch never renders the PREVIOUS
                // pane's stale path/branch/chips/Reveal while `make()` resolves the
                // new one. A remote presentation change also re-seeds it so a
                // remote cwd update replaces the prior path immediately. NOT on
                // same-pane title churn — that would blink the chips (the
                // carry-forward below preserves them there instead).
                if !hasResolved || activePaneID != resolvedPaneID || remotePresentationChanged {
                    model = preview
                }
                if resolvedPaneID != activePaneID { resolvedPaneID = activePaneID }

                // Reflect a known-remote active pane SYNCHRONOUSLY. Declared SSH
                // identity is authoritative even before title observation reports
                // a host. Without this, a local→remote transition keeps showing the stale local path,
                // chips, and Reveal/Copy through the async make() — clickable on a
                // pane that is no longer local. `content` gates on model.remoteHost,
                // so this flips to the remote indicator immediately. The model
                // helper guards each write on an ACTUAL change so a same-pane title
                // spinner (INT-523) doesn't re-invalidate the view on every OSC tick.
                model.synchronizeExecutionPresentation(with: activePane)

                // The inputs that drive make()'s OUTPUT (cwd / pane / remote / focus).
                // A re-fire that leaves these unchanged is title-only churn (see the
                // debounce below). Captured for BOTH the remote and local paths so a
                // remote→local transition reads as a change and resolves promptly
                // rather than being mistaken for title churn and debounced.
                let resolveInputs = TerminalPathBarResolvePolicy.ResolveInputs(
                    activePaneID: activePaneID,
                    workingDirectory: session.activePane?.workingDirectory
                        ?? session.workingDirectory,
                    executionPlan: activeExecutionPlan,
                    remoteHost: activeHost,
                    remoteWorkingDirectory: activePane?.remoteWorkingDirectory,
                    remoteConnectionHealth: activeHealth,
                    isActive: isWindowActive
                )

                // Remote-presenting SSH pane: the local cwd/branch/git state is the STALE
                // LOCAL machine's, so `make()`'s filesystem walk + git reads would be
                // discarded — skip them entirely (title churn over SSH would repeat
                // the work). The remote indicator renders from model.remoteHost. Clear
                // chips only when set, for the same no-churn reason as the flip above.
                if activeHost != nil {
                    if model.pullRequest != nil { model.pullRequest = nil }
                    if model.gitStatus != nil { model.gitStatus = nil }
                    if model.ciStatus != nil { model.ciStatus = nil }
                    hasResolved = true
                    if lastResolveInputs != resolveInputs { lastResolveInputs = resolveInputs }
                    return
                }

                // INT-523: gate the uncached make() walk behind a title-settle
                // debounce. A high-frequency agent-TUI title spinner (Claude Code,
                // Codex) re-fires this task with cwd/pane/remote/focus all unchanged;
                // without the gate that re-walked the repo many times/sec (CPU heat,
                // scroll stutter). A substantive change resolves immediately; a
                // title-only re-fire waits for the title to settle — `.task(id:)`
                // cancels this pending walk on the next title tick, so make() runs at
                // most once per settle, while an in-place `git checkout` (cwd
                // unchanged, only the prompt-embedded title changes) still refreshes
                // the branch chip on settle.
                if TerminalPathBarResolvePolicy.classify(
                    previous: lastResolveInputs,
                    current: resolveInputs
                ) == .debounced {
                    do {
                        try await Task.sleep(for: TerminalPathBarResolvePolicy.titleSettleDelay)
                    } catch {
                        return  // a newer title tick cancelled us; its settle resolves
                    }
                }

                let session = session
                // Detached → does NOT inherit cancellation: this fs+git walk always
                // runs to completion even if a title tick cancels us mid-flight. The
                // `guard` below drops the stale result. Immediate-path bursts (rapid
                // cwd/pane changes) therefore each run one full walk — bounded and rare
                // versus the title churn this gates, so not worth threading a
                // cancellation checkpoint into the synchronous walk.
                var resolved: TerminalPathBarModel
                while true {
                    let revision = headReadRevision
                    resolved = await Task.detached(priority: .utility) {
                        TerminalPathBarModel.make(session: session)
                    }.value
                    guard !Task.isCancelled else { return }
                    // Retry only when a HEAD event or another committed read superseded us.
                    if revision == headReadRevision { break }
                }
                headReadRevision &+= 1

                // Advance the classifier baseline ONLY now that the walk has committed
                // (past the cancellation gate) — never before the await. If a title
                // tick cancels this task mid-walk, `lastResolveInputs` must stay at the
                // last RESOLVED inputs so the retry still classifies a substantive
                // change (e.g. a cwd change buried in agent title churn) as `.immediate`
                // and re-walks — instead of mistaking it for title-only churn and
                // debouncing the retry until the agent goes quiet (the path bar would
                // otherwise show the wrong repo/branch for the whole agent run).
                if lastResolveInputs != resolveInputs { lastResolveInputs = resolveInputs }

                // Carry the resolved PR + git status forward when the repo root AND
                // branch are unchanged so a mere title re-fire (which clears
                // `make`'s default-nil fields) doesn't flash the chips off and back
                // on. Both must match: comparing branch alone would carry repo A's
                // state into repo B when both sit on `main` during the lookup window.
                let previousPullRequest = model.pullRequest
                let previousGitStatus = model.gitStatus
                let previousCIStatus = model.ciStatus
                let previousRepoRoot = model.repoRootPath
                let previousBranch = model.gitBranch
                if model.repoRootPath != resolved.repoRootPath
                    || !PathBarForgeBadgeKey.sameRef(model.gitBranch, resolved.gitBranch) || model.branch != resolved.branch
                {
                    headRevision &+= 1
                }
                model = resolved
                let revision = headRevision
                if resolved.repoRootPath == previousRepoRoot,
                    PathBarForgeBadgeKey.sameRef(resolved.gitBranch, previousBranch)
                {
                    model.pullRequest = previousPullRequest
                    model.gitStatus = previousGitStatus
                    model.ciStatus = previousCIStatus
                }
                hasResolved = true

                // A pane that became remote between the sync check and now is caught
                // by the next resolve (remoteHost is in resolveKey); here we know the
                // active pane is local, so proceed to the local lookups.

                // Gate git/gh on the VALIDATED repo root — never run a subprocess
                // against a `.git` that failed the model's admin-dir validation.
                guard let repoRoot = resolved.validatedRepoRootPath else {
                    displayedPullRequestMatch = nil
                    model.pullRequest = nil
                    model.gitStatus = nil
                    model.ciStatus = nil
                    return
                }

                let gitStatus = await GitStatusResolver.shared.status(
                    repoRoot: repoRoot, branch: resolved.gitBranch ?? ""
                )
                guard !Task.isCancelled, revision == headRevision,
                    model.repoRootPath == repoRoot, PathBarForgeBadgeKey.sameRef(model.gitBranch, resolved.gitBranch)
                else { return }
                model.gitStatus = gitStatus
            }
    }

    var forgeBadgeKey: PathBarForgeBadgeKey? {
        guard let pane = session.activePane, pane.executionPlan == .local,
            pane.remotePresentationHost == nil,
            let resolvedInputs = lastResolveInputs, resolvedInputs.activePaneID == pane.id,
            resolvedInputs.workingDirectory == pane.workingDirectory,
            let root = model.validatedRepoRootPath, let branch = model.gitBranch
        else { return nil }
        return PathBarForgeBadgeKey(root: root, branch: branch, generation: SourceControlProfiles.shared.generation)
    }
}
