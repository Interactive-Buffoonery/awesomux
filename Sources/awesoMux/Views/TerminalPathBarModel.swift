import AwesoMuxCore
import Foundation

struct TerminalPathBarModel: Equatable, Sendable {
    var project: String
    var path: String
    var activePaneTitle: String
    var branch: String?
    var revealURL: URL?
    var copyPath: String
    /// Filesystem path of the enclosing git repo root, or nil when the cwd isn't
    /// inside a repo. Drives the display path (set for any `.git` marker).
    var repoRootPath: String?
    /// Repo root whose `.git` admin dir passed validation — the only root we run
    /// git/gh subprocesses against, so an attacker-shaped `.git` never gets git
    /// invoked on it. Non-nil even for a detached-but-valid repo (where
    /// `gitBranch` is nil but dirty status is still meaningful).
    var validatedRepoRootPath: String?
    /// The raw local branch name (`refs/heads/<name>`), or nil for a detached
    /// HEAD / non-branch ref. Drives the `gh` PR lookup + its cache key; distinct
    /// from the display `branch`, which may be shortened or a short SHA.
    var gitBranch: String?
    /// Validated per-worktree HEAD, also used by the local vnode watcher.
    var gitHeadURL: URL?
    /// The open PR for `gitBranch`, filled in by a second async pass after the
    /// fast local resolution (see `TerminalPathBarView`). Nil until resolved.
    var pullRequest: PullRequestInfo?
    /// Working-copy dirty/ahead/behind state, filled in by an async pass after the
    /// fast local resolution. Nil until resolved (or when not a git repo).
    var gitStatus: GitStatusInfo?
    /// CI state for the branch's newest GitHub Actions run, filled in by an async
    /// pass after the fast local resolution. Nil until resolved (or when passing /
    /// no runs / not a GitHub repo).
    var ciStatus: CIStatusInfo?
    /// The remote host shown for the active pane, else nil. A declared SSH
    /// target wins over title-derived observation. When non-nil the bar shows a
    /// remote indicator and suppresses every local-only affordance — the
    /// cwd/git state may belong to the local machine and must not be acted on.
    var remoteHost: String?
    var executionPlan: PaneExecutionPlan
    /// Runtime-only remote connection health for the active pane.
    var remoteConnectionHealth: RemoteConnectionHealth

    /// Keeps execution-location presentation current while an asynchronous
    /// filesystem resolution is pending. Declared SSH identity remains
    /// authoritative even before terminal-title observation reports a host.
    mutating func synchronizeExecutionPresentation(with pane: TerminalPane?) {
        let remoteHost = pane?.remotePresentationHost
        let executionPlan = pane?.executionPlan ?? .local
        let remoteConnectionHealth = pane?.remoteConnectionHealth ?? .active

        if self.remoteHost != remoteHost { self.remoteHost = remoteHost }
        if self.executionPlan != executionPlan { self.executionPlan = executionPlan }
        if self.remoteConnectionHealth != remoteConnectionHealth {
            self.remoteConnectionHealth = remoteConnectionHealth
        }
    }

    var accessibilityLabel: String {
        // Speak the full home-abbreviated, deep-collapsed, length-capped path
        // (front-truncated so the leaf survives) rather than the visual
        // `path`, which is only the repo-relative tail. `copyPath` is the
        // absolute real path, the right input for the formatter.
        "Path Bar, \(project), \(TerminalAccessibilityPathFormatter.format(copyPath))"
    }

    /// Empty model shown before the first async resolution completes.
    static let placeholder = TerminalPathBarModel(
        project: "",
        path: "",
        activePaneTitle: "",
        branch: nil,
        revealURL: nil,
        copyPath: "",
        repoRootPath: nil,
        validatedRepoRootPath: nil,
        gitBranch: nil,
        pullRequest: nil,
        gitStatus: nil,
        ciStatus: nil,
        remoteHost: nil,
        executionPlan: .local,
        remoteConnectionHealth: .active
    )

    /// Cheap, no-I/O first paint. Derives project/path from string operations
    /// only — no filesystem walk, no git reads — so it is safe to call on the
    /// main thread while the authoritative `make(session:)` resolves off-thread.
    static func preview(
        session: TerminalSession,
        homeDirectory: URL = TerminalPathBarModel.defaultHomeDirectory
    ) -> TerminalPathBarModel {
        let pane =
            session.activePane
            ?? TerminalPane(
                title: session.title,
                workingDirectory: session.workingDirectory,
                executionPlan: .local
            )
        if let remoteModel = remoteModel(for: pane) {
            return remoteModel
        }
        let info = PathInfo(previewing: pane.workingDirectory, homeDirectory: homeDirectory)
        return TerminalPathBarModel(
            project: info.project,
            path: info.displayPath,
            activePaneTitle: TerminalAccessibilityPathFormatter.sanitizedForSpeech(pane.title),
            branch: nil,
            revealURL: nil,
            copyPath: info.copyPath,
            repoRootPath: nil,
            validatedRepoRootPath: nil,
            gitBranch: nil,
            pullRequest: nil,
            gitStatus: nil,
            ciStatus: nil,
            remoteHost: pane.remoteHost,
            executionPlan: pane.executionPlan,
            remoteConnectionHealth: pane.remoteConnectionHealth
        )
    }

    /// Authoritative resolution. Walks the filesystem and reads git state, so it
    /// MUST run off the main thread (see `TerminalPathBarView`'s `.task`).
    static func make(
        session: TerminalSession,
        fileManager: FileManager = .default,
        homeDirectory: URL = TerminalPathBarModel.defaultHomeDirectory
    ) -> TerminalPathBarModel {
        let pane =
            session.activePane
            ?? TerminalPane(
                title: session.title,
                workingDirectory: session.workingDirectory,
                executionPlan: .local
            )
        return make(
            pane: pane,
            session: session,
            fileManager: fileManager,
            homeDirectory: homeDirectory
        )
    }

    /// The same resolution for a caller that already knows which pane it means —
    /// a generated document tab refreshing for the terminal it came from, which
    /// need not be the session's active pane.
    static func make(
        pane: TerminalPane,
        session: TerminalSession,
        lookupDirectory: String? = nil,
        fileManager: FileManager = .default,
        homeDirectory: URL = TerminalPathBarModel.defaultHomeDirectory
    ) -> TerminalPathBarModel {
        if let remoteModel = remoteModel(for: pane) {
            return remoteModel
        }
        let pathInfo = PathInfo(
            workingDirectory: lookupDirectory ?? pane.workingDirectory,
            fallbackProject: session.title,
            fileManager: fileManager,
            homeDirectory: homeDirectory
        )

        return TerminalPathBarModel(
            project: pathInfo.project,
            path: pathInfo.displayPath,
            activePaneTitle: TerminalAccessibilityPathFormatter.sanitizedForSpeech(pane.title),
            branch: pathInfo.branch,
            revealURL: pathInfo.revealURL,
            copyPath: pathInfo.copyPath,
            repoRootPath: pathInfo.repoRootPath,
            validatedRepoRootPath: pathInfo.validatedRepoRootPath,
            gitBranch: pathInfo.gitBranch,
            gitHeadURL: pathInfo.gitHeadURL,
            pullRequest: nil,
            gitStatus: nil,
            ciStatus: nil,
            remoteHost: pane.remoteHost,
            executionPlan: pane.executionPlan,
            remoteConnectionHealth: pane.remoteConnectionHealth
        )
    }

    private static func remoteModel(for pane: TerminalPane) -> TerminalPathBarModel? {
        guard let remoteHost = pane.remotePresentationHost else { return nil }
        // An observed remote without a delivered directory falls through to
        // `~` instead of the local checkout still tracked in `workingDirectory`.
        // A declared SSH plan can retain the local directory from conversion;
        // only delivered remote metadata proves this display's provenance.
        let pathSource = pane.remoteWorkingDirectory
        let rawPath = pathSource?.trimmingCharacters(in: .newlines)
        let displayPath =
            if let rawPath, !rawPath.isEmpty {
                rawPath
            } else {
                "~"
            }
        return TerminalPathBarModel(
            project: (displayPath as NSString).lastPathComponent,
            path: displayPath,
            activePaneTitle: TerminalAccessibilityPathFormatter.sanitizedForSpeech(pane.title),
            branch: nil,
            revealURL: nil,
            copyPath: rawPath?.isEmpty == false ? displayPath : "",
            repoRootPath: nil,
            validatedRepoRootPath: nil,
            gitBranch: nil,
            pullRequest: nil,
            gitStatus: nil,
            ciStatus: nil,
            remoteHost: remoteHost,
            executionPlan: pane.executionPlan,
            remoteConnectionHealth: pane.remoteConnectionHealth
        )
    }

    // Resolved once per process — the home directory can't change mid-run, so
    // rebuilding the URL on every call was pure waste (mirrors the cache in
    // TerminalAccessibilityPathFormatter). Canonical so the no-I/O preview's
    // `collapseHome` matches ingest-canonicalized working directories under a
    // symlinked home (INT-498) — the async `make` path re-resolves and is
    // unaffected either way.
    static let defaultHomeDirectory = URL(
        fileURLWithPath: WorkingDirectoryValidator.canonicalHomeDirectory,
        isDirectory: true
    )
}
