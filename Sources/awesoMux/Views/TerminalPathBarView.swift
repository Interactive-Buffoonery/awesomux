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

    @State var model: TerminalPathBarModel = .placeholder
    @State var installedIDEs: [InstalledIDE] = []
    @State var ideTargetURLForOpenMenu: URL?
    @State var revealURLForOpenMenu: URL?
    @State var copyPathForOpenMenu: String?
    @State private var hasResolved = false
    @State private var isForgeAppActive = NSApp.isActive
    @State private var forgeRefreshRevision: UInt64 = 0
    @State private var requestedForgeKey: PathBarForgeBadgeKey?
    @State private var forgeIdentityRevision: UInt64 = 0
    @State private var forgeTargets: [ForgeRepository] = []
    @State private var forgeRefreshProblem: String?
    @State private var lastAutomaticForgeAttempt: (key: PathBarForgeBadgeKey, time: ContinuousClock.Instant)?
    @State var displayedPullRequestMatch: ForgePullRequestMatch?
    @State var displayedForgeBadgeKey: PathBarForgeBadgeKey?
    @State private var headRevision: UInt64 = 0
    @State private var headReadRevision: UInt64 = 0
    /// The active pane the current `model` was built for. Used to re-seed the cheap
    /// preview on a pane SWITCH (vs same-pane title churn), so a switch never paints
    /// the previous pane's stale path/branch/chips while `make()` resolves.
    @State private var resolvedPaneID: TerminalPane.ID?
    /// The make()-affecting inputs (cwd / pane / remote / focus) of the last resolve.
    /// Lets the resolve task tell a substantive re-fire from title-only churn so the
    /// latter is debounced instead of re-walking the repo on every OSC title tick
    /// (INT-523). nil until the first resolve completes.
    @State private var lastResolveInputs: TerminalPathBarResolvePolicy.ResolveInputs?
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

    private var forgeBadgeKey: PathBarForgeBadgeKey? {
        guard let pane = session.activePane, pane.executionPlan == .local,
            pane.remotePresentationHost == nil,
            let resolvedInputs = lastResolveInputs, resolvedInputs.activePaneID == pane.id,
            resolvedInputs.workingDirectory == pane.workingDirectory,
            let root = model.validatedRepoRootPath, let branch = model.gitBranch
        else { return nil }
        return PathBarForgeBadgeKey(root: root, branch: branch, generation: SourceControlProfiles.shared.generation)
    }
}

extension TerminalPathBarView {

    private func requestForgeRefresh() {
        requestedForgeKey = forgeBadgeKey
        forgeRefreshRevision &+= 1
    }

    private var forgeBadgeTaskKey: PathBarForgeBadgeTaskKey {
        PathBarForgeBadgeTaskKey(
            source: isWindowActive && isForgeAppActive ? forgeBadgeKey : nil,
            refreshRevision: forgeRefreshRevision
        )
    }

    var hasCurrentForgeBadges: Bool {
        displayedForgeBadgeKey != nil && displayedForgeBadgeKey == forgeBadgeKey
    }

    @MainActor
    private func refreshForgeBadges(key: PathBarForgeBadgeKey, intent: ForgeIntent) async {
        guard isWindowActive, NSApp.isActive else { return }
        let profiles = SourceControlProfiles.shared
        if intent == .automatic {
            guard profiles.profiles.contains(where: \.automatic) else { return }
            let clock = ContinuousClock()
            if let last = lastAutomaticForgeAttempt, last.key == key,
                last.time.duration(to: clock.now) < .seconds(10)
            {
                try? await clock.sleep(until: last.time.advanced(by: .seconds(10)))
                guard !Task.isCancelled, forgeBadgeKey == key, NSApp.isActive else { return }
            }
            lastAutomaticForgeAttempt = (key, clock.now)
        }

        do {
            let source = try await ForgeDiscovery.source(repoRoot: key.root, branch: key.branch)
            guard !Task.isCancelled, forgeBadgeKey == key, NSApp.isActive else { return }
            if displayedForgeBadgeKey != key || forgeTargets != source.targets {
                displayedForgeBadgeKey = nil
                displayedPullRequestMatch = nil
                model.pullRequest = nil
                model.ciStatus = nil
            }
            forgeTargets = source.targets
            guard intent != .automatic || source.head.profile.automatic else { return }

            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && forgeBadgeKey == key && forgeTargets == source.targets
                    && profiles.isCurrent(source.head.profile)
            }
            @MainActor func canPublish(_ generation: UUID) async -> Bool {
                // Rotation can revoke the old token during this very lookup.
                let revision = forgeIdentityRevision
                let current = await ForgeClient.shared.currentCredentialGeneration(for: source.head.profile)
                return generation == current && revision == forgeIdentityRevision && isCurrent()
            }
            @MainActor func checkSourceAfterFailure() async -> Bool {
                guard isCurrent() else { return false }
                // A failed request can bypass discovery's final remote check after its sibling published.
                let current = try? await ForgeDiscovery.source(repoRoot: key.root, branch: key.branch)
                guard isCurrent() else { return false }
                guard current?.targets == source.targets else {
                    forgeTargets = []
                    displayedForgeBadgeKey = nil
                    displayedPullRequestMatch = nil
                    model.pullRequest = nil
                    model.ciStatus = nil
                    if intent == .explicit { forgeRefreshProblem = refreshMessage(ForgeDiscoveryError.sourceChanged) }
                    return false
                }
                return true
            }
            @MainActor func refreshWorkflow() async -> Error? {
                do {
                    let result = try await ForgeDiscovery.latestWorkflow(source: source, intent: intent)
                    guard await canPublish(result.credentialGeneration) else { return nil }
                    model.ciStatus = result.status
                    displayedForgeBadgeKey = key
                    return nil
                } catch {
                    guard await checkSourceAfterFailure() else { return nil }
                    if !canKeepBadges(after: error) { model.ciStatus = nil }
                    return error
                }
            }
            @MainActor func refreshPullRequest() async -> Error? {
                do {
                    let match = try await ForgeDiscovery.pullRequest(source: source, intent: intent)
                    if let match {
                        guard await canPublish(match.credentialGeneration) else { return nil }
                    }
                    guard isCurrent() else { return nil }
                    displayedPullRequestMatch = match
                    model.pullRequest = match?.info
                    displayedForgeBadgeKey = key
                    return nil
                } catch {
                    guard await checkSourceAfterFailure() else { return nil }
                    if !canKeepBadges(after: error) {
                        displayedPullRequestMatch = nil
                        model.pullRequest = nil
                    }
                    return error
                }
            }
            async let workflowFailure = refreshWorkflow()
            let failure = await refreshPullRequest()
            let workflowError = await workflowFailure
            if isCurrent(), intent == .explicit, let problem = failure ?? workflowError {
                forgeRefreshProblem = refreshMessage(problem)
            }
        } catch {
            guard !Task.isCancelled, forgeBadgeKey == key else { return }
            displayedPullRequestMatch = nil
            model.pullRequest = nil
            model.ciStatus = nil
            if intent == .explicit { forgeRefreshProblem = refreshMessage(error) }
        }
    }

    private func canKeepBadges(after error: Error) -> Bool {
        if error is CancellationError { return true }
        return switch error as? ForgeError {
        case .paused, .offline, .transportFailure, .providerStatus(500...599), .providerStatus(429): true
        default: false
        }
    }

    private func refreshMessage(_ error: Error) -> String {
        switch error as? ForgeError {
        case .paused(_, let until):
            if let until { return String(localized: "The connection is paused until \(until.formatted()).") }
            return String(localized: "The connection is temporarily paused.")
        case .offline, .transportFailure:
            return String(localized: "Check your network and GitHub CLI connection, then try again.")
        case .authenticationRequired, .accountMismatch, .profileChanged:
            return String(localized: "Use Test Connection in Settings → Source Control to verify this account.")
        default:
            return String(localized: "Check the remote and account in Settings → Source Control.")
        }
    }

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
    private var headWatchURL: URL? {
        guard model.remoteHost == nil,
            session.activePane?.remotePresentationHost == nil,
            lastResolveInputs?.activePaneID == session.activePane?.id,
            lastResolveInputs?.workingDirectory == (session.activePane?.workingDirectory ?? session.workingDirectory)
        else { return nil }
        return model.gitHeadURL
    }

    private struct HeadWatchKey: Equatable {
        var presentation: MenuDismissKey
        var url: URL?
    }

    private struct HeadStatusKey: Equatable {
        var presentation: MenuDismissKey
        var url: URL?
        var revision: UInt64
    }

    private var headStatusKey: HeadStatusKey {
        HeadStatusKey(presentation: menuDismissKey, url: headWatchURL, revision: headRevision)
    }

    @MainActor
    private func refreshHeadGitStatus(key: HeadStatusKey) async {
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
    private func watchHead(url: URL, session: TerminalSession) async {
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

    private var resolveKey: ResolveKey {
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
    private var aheadBehindHint: String? {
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
    private var aheadBehindAccessibility: String? {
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

extension TerminalPathBarView {
    @ViewBuilder
    var branchChip: some View {
        if let branch = model.branch {
            Button {
                toggleBranchMenu()
            } label: {
                PathBarChip(
                    icon: "arrow.triangle.branch",
                    label: branch,
                    tone: Color.aw.peach,
                    hint: aheadBehindHint,
                    isLoading: branchMenuLoad.isLoading
                )
                .frame(minHeight: 24)
                .contentShape(RoundedRectangle(cornerRadius: AwRadius.pill))
            }
            .buttonStyle(.plain)
            // Stays enabled even on detached HEAD / no repo: the right-click
            // Copy Branch action and the a11y action below must survive that
            // state. `toggleBranchMenu()` already no-ops via its own `guard
            // let` when `validatedRepoRootPath`/`gitBranch` are nil, so the
            // button is safely inert rather than actually disabled.
            .help(branchChipHelp(branch: branch))
            // Mirrors `PathBarPRChip`/`PathBarCIChip`: the Button carries
            // accessibility identity and the context menu; the label
            // (`PathBarChip`) is plain visuals only.
            .accessibilityElement(children: .combine)
            .accessibilityLabel(branchChipAccessibilityLabel(branch: branch))
            .accessibilityValue(
                Text(
                    branchMenuLoad.isLoading
                        ? String(localized: "Loading branches…", comment: "Branch chip status while the branch list is being read") : ""
                )
            )
            .accessibilityHint(
                // A promise of an action that won't fire is a lie to
                // VoiceOver users — only advertise the foldout when
                // `toggleBranchMenu()` can actually open it.
                model.gitBranch != nil && model.validatedRepoRootPath != nil
                    ? "Opens the branch list."
                    : ""
            )
            .accessibilityActions {
                Button("Copy Branch") { copyBranch(branch) }
                if forgeBadgeKey != nil {
                    Button("Refresh Pull Request and Workflow") { requestForgeRefresh() }
                }
            }
            .contextMenu {
                Button {
                    copyBranch(branch)
                } label: {
                    Label("Copy Branch", systemImage: "doc.on.doc")
                }
                if forgeBadgeKey != nil {
                    Button {
                        requestForgeRefresh()
                    } label: {
                        Label("Refresh Pull Request and Workflow", systemImage: "arrow.clockwise")
                    }
                }
            }
        }
    }
}

extension TerminalPathBarView {
    var openTargetControls: some View {
        pathButton
            .overlay(alignment: .bottomLeading) {
                if presentedMenu == .openTarget {
                    // This is intentionally an in-place foldout, rather than a native
                    // popover: it sits above the path control with the shared overlay
                    // gap, without a speech-bubble arrow competing with the workspace name.
                    VStack(alignment: .leading, spacing: 0) {
                        OpenTargetMenu(
                            installedIDEs: orderedInstalledIDEs,
                            showsIDEOptions: ideTargetURLForOpenMenu != nil,
                            accent: Color.aw.accent(accent),
                            appIcon: { AnyView(appIcon(for: $0)) },
                            onOpenInIDEWithApp: { ide in
                                presentedMenu = nil
                                guard let targetURL = ideTargetURLForOpenMenu else { return }
                                openInIDEWithApp?(targetURL, ide)
                            },
                            onOpenInFinder: {
                                presentedMenu = nil
                                guard let revealURL = revealURLForOpenMenu else { return }
                                revealInFinder(revealURL)
                            },
                            onCopyPath: {
                                guard let capturedPath = copyPathForOpenMenu else { return }
                                copyPath(capturedPath)
                            },
                            onCopyPathAcknowledged: {
                                presentedMenu = nil
                            }
                        )

                        // Align to the path controls' minimum touch height, plus
                        // the shared visual gap for elevated overlays.
                        Color.clear.frame(height: 24 + AwSpacing.overlayGap)
                    }
                    .zIndex(1)
                }
            }
    }

    @MainActor
    private func toggleBranchMenu() {
        if presentedMenu == .branches {
            presentedMenu = nil
            return
        }
        // Snapshot before the await: the model can re-resolve and the active pane
        // can change while git runs; the menu must open against the repo/branch
        // the user clicked on — or not at all.
        let model = model
        guard let repoRoot = model.validatedRepoRootPath,
            let currentBranch = model.gitBranch
        else { return }
        guard let request = branchMenuLoad.begin() else { return }
        Task {
            let branches = await BranchListResolver.shared.branches(repoRoot: repoRoot)
            // Drop a stale completion. These events invalidate the pending lookup
            // mid-flight: a pane switch, a workspace switch, a same-pane `cd`
            // (all three invalidate via `.onChange(of: menuDismissKey)`), or
            // the user opening/closing a menu during the await — the ABA case
            // where `presentedMenu` goes nil → open → nil and back
            // (`.onChange(of: presentedMenu)`). None of these can be read live
            // off `session`: it's a value-type property captured with this view
            // struct at `.task` start, so `session.activePane?.id` read here
            // after the await is the SAME frozen snapshot compared against
            // itself, never the live pane (the bridge-cwd poll's live-store-read
            // comment above is the identical lesson). Disappearance also invalidates.
            guard branchMenuLoad.finish(request) else { return }
            // The pinned row shows the SANITIZED display branch (`model.branch`),
            // never the raw `gitBranch` — a bidi-spoofed HEAD must not bypass the
            // chip's own defense just because it's rendered from the menu instead.
            currentBranchForMenu = model.branch
            // nil stays nil: the menu distinguishes "git failed" from "one branch".
            // `otherBranches` still dedupes against the RAW `currentBranch`: that
            // must match `for-each-ref`'s byte-for-byte output, not the sanitized
            // display string.
            branchesForMenu = branches.map {
                BranchListMenuModel.otherBranches(branches: $0, currentBranch: currentBranch)
            }
            presentedMenu = .branches
        }
    }

    private func appIcon(for ide: InstalledIDE) -> some View {
        Image(nsImage: NSWorkspace.shared.icon(forFile: ide.applicationURL.path))
            .resizable()
            .scaledToFit()
            .frame(width: 16, height: 16)
            .accessibilityHidden(true)
    }

    func revealInFinder() {
        guard let revealURL = model.revealURL else {
            return
        }

        revealInFinder(revealURL)
    }

    func revealInFinder(_ revealURL: URL) {
        guard
            ExecutionContext(plan: model.executionPlan)
                .capability(.revealInFinder).isAllowed
        else { return }
        NSWorkspace.shared.activateFileViewerSelecting([revealURL])
    }

    func copyPath() {
        copyPath(model.copyPath)
    }

    func copyPath(_ path: String) {
        guard
            ExecutionContext(plan: model.executionPlan)
                .capability(.copyLocalPath).isAllowed
        else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    /// Visual tooltip for the branch chip: arrows, not spoken words — mirrors
    /// `PathBarChip`'s old internal `.help`, now that the label moved to the
    /// wrapping Button.
    private func branchChipHelp(branch: String) -> String {
        aheadBehindHint.map { "Git branch \(branch), \($0)" } ?? "Git branch \(branch)"
    }

    /// Spoken counterpart of `branchChipHelp` — `aheadBehindAccessibility`
    /// reads "N ahead, M behind" instead of arrow glyphs.
    private func branchChipAccessibilityLabel(branch: String) -> String {
        aheadBehindAccessibility.map { "Git branch \(branch), \($0)" } ?? "Git branch \(branch)"
    }

    private func copyBranch(_ branch: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(branch, forType: .string)
    }

    func openInBrowser(_ url: URL) {
        // The URL is https-gated at parse time, but it originates from the repo's
        // git remote (a trust boundary), so route it through the same classifier
        // every terminal hyperlink uses — it block-confirms homograph hosts,
        // embedded userinfo, bidi-spoofed paths, and non-allowlisted schemes.
        GhosttyRuntime.openURL(url)
    }

    func copyURL(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }
}
