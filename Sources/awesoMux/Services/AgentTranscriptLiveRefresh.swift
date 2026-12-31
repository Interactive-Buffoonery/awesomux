import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Foundation

// MARK: - AgentTranscriptRenderGate

/// Orders the cache writes of every render of one transcript tab, so a slow
/// render can never land on top of a newer one.
///
/// `Task.isCancelled` cannot do this job, twice over. A render runs on a
/// detached task, where `Task.isCancelled` reports *that* task rather than the
/// loop that dispatched it; and `.task(id:)` cancellation does not reach an
/// already-dispatched render at all, so a superseded SwiftUI task generation
/// can still finish late and overwrite newer bytes — the transcript visibly
/// moving backwards on screen. A render therefore claims a stamp before it
/// starts and may write only while that stamp is still the newest one claimed.
/// Cancelling a loop supersedes its in-flight render by claiming a stamp
/// nobody will use.
///
/// The view owns this in `@State` rather than the loop owning it, because it
/// has to outlive the loop it belongs to — the same reason
/// `DocumentPaneView.watcherReloadGeneration` is view state.
final class AgentTranscriptRenderGate: Sendable {
    private let lock = NSLock()
    // `nonisolated(unsafe)` promise: read and written only under `lock`.
    nonisolated(unsafe) private var latest = 0

    init() {}

    /// Stamps a render that is about to start.
    func claim() -> Int {
        lock.withLock {
            latest += 1
            return latest
        }
    }

    /// Whether the render holding `stamp` is still the newest one.
    ///
    /// Asked as the first statement of the cache write's own critical section,
    /// not merely before the write is attempted: `AgentTranscriptStore` writes
    /// under a different lock, so an answer produced outside it can be true and
    /// already stale by the time the bytes land. There is no window between the
    /// answer and the write only because the two share one lock.
    func isCurrent(_ stamp: Int) -> Bool {
        lock.withLock { latest == stamp }
    }

    /// Supersedes every in-flight render without starting one.
    func invalidate() {
        _ = claim()
    }
}

@MainActor
final class AgentTranscriptWatcherTeardown {
    private var stopOperation: (@MainActor () -> Void)?

    init(_ stopOperation: @MainActor @escaping () -> Void) {
        self.stopOperation = stopOperation
    }

    func stop() {
        let operation = stopOperation
        stopOperation = nil
        operation?()
    }
}

// MARK: - AgentTranscriptLiveRefresh

/// Keeps one mounted agent-transcript tab current while its session keeps
/// appending to the provider's JSONL.
///
/// Full discovery resolves an `AgentTranscript`, which is then pinned until a
/// source failure requires exact-identity recovery. Every ordinary pass
/// re-opens *that* file. Re-opening is not incidental —
/// a `SecureFileReadHandle` can only vouch for the length it validated, so
/// appended bytes are invisible until the path is opened again, and opening it
/// again re-runs the owner, regular-file, and symlink checks against the
/// current inode (ADR-0033).
@MainActor
final class AgentTranscriptLiveRefresh {

    /// Whether this loop can follow the provider's transcript representation.
    ///
    /// This loop reopens one securely resolved JSONL file and watches its
    /// provider hierarchy. OpenCode is a supported transcript provider, but its
    /// transcript is a SQLite snapshot and needs a separate database/WAL refresh
    /// adapter rather than being routed through this file-based loop.
    static func supports(agentKind: AgentKind) -> Bool {
        switch agentKind {
        case .claudeCode, .codex, .piAgent, .antigravity:
            return true
        case .openCode, .grok, .hermes, .shell, .generic:
            return false
        }
    }

    // MARK: Seams

    /// A missing log may appear on retry. Preserve the failure type so
    /// ownership and size refusals stop recovery immediately.
    typealias DiscoverOperation =
        @Sendable () async -> Result<AgentTranscript, AgentTranscriptUnavailable>

    /// Re-reads, re-renders, and stores `transcript`, consulting the second
    /// argument inside the cache write's critical section.
    typealias RefreshOperation =
        @Sendable (AgentTranscript, @Sendable () -> Bool) async ->
        Result<URL, AgentTranscriptOpenFailure>

    /// Starts observing `url`, invoking the callback for every filesystem
    /// event, and returns the teardown.
    typealias WatchOperation =
        @MainActor (URL, @MainActor @escaping () -> Void) ->
        (@MainActor () -> Void)?

    // MARK: Failure policy

    enum FailureResponse: Equatable {
        case continueFollowing
        case rediscover
        case giveUp
    }

    /// Count consecutive failures. A successful render resets the budget
    /// so unrelated transient errors cannot exhaust it over a long session.
    /// When retries run out the tab keeps its last good render.
    static let maximumRediscoveries = 3

    /// Exhaustive on purpose: a new failure case should be a compile error
    /// here, not a silent inheritance of whichever branch a `default` picked.
    static func response(to failure: AgentTranscriptOpenFailure) -> FailureResponse {
        switch failure {
        case .cacheWriteFailed:
            return .continueFollowing
        case .unavailable(let reason):
            switch reason {
            case .notFound:
                // Source gone or moved. Discovery finds it, or gives up for us.
                return .rediscover
            case .unreadable(.unreadable):
                // Transient I/O, or the inode was replaced under us.
                return .rediscover
            case .unreadable(.wrongOwner), .unreadable(.notRegularFile), .unreadable(.tooLarge):
                // Security and size refusals, not transients — the same file
                // fails the same way every time.
                return .giveUp
            case .remoteExecution, .unsupportedAgent, .invalidSessionID, .noSessionIdentity,
                .searchLimitReached, .databaseUnavailable:
                return .giveUp
            }
        }
    }

    // MARK: State

    enum Outcome {
        case cancelled
        case continueFollowing
        case giveUp
        case recover(catchUp: Bool)
    }

    let gate: AgentTranscriptRenderGate
    let onPin: @MainActor (AgentTranscript) -> Void
    let discover: DiscoverOperation
    let refresh: RefreshOperation
    let watch: WatchOperation
    let recoveryWatch: WatchOperation
    let recoveryWatchURL: URL?
    var pinned: AgentTranscript?
    /// Consecutive failures, reset by any successful render (see
    /// `maximumRediscoveries`). An instance property rather than a `run()`
    /// local so `render` can reset it where the success actually happens.
    var sourceRecoveryFailures = 0
    // MARK: Lifecycle

    init(
        gate: AgentTranscriptRenderGate,
        pinned: AgentTranscript?,
        onPin: @MainActor @escaping (AgentTranscript) -> Void,
        discover: @escaping DiscoverOperation,
        refresh: @escaping RefreshOperation,
        watch: @escaping WatchOperation,
        recoveryWatch: WatchOperation? = nil,
        recoveryWatchURL: URL? = nil
    ) {
        self.gate = gate
        self.pinned = pinned
        self.onPin = onPin
        self.discover = discover
        self.refresh = refresh
        self.watch = watch
        self.recoveryWatch = recoveryWatch ?? watch
        self.recoveryWatchURL = recoveryWatchURL
    }

    /// The production loop for one document tab.
    convenience init(
        identity: AgentTranscriptIdentity,
        configHome: URL,
        gate: AgentTranscriptRenderGate,
        pinned: AgentTranscript?,
        store: AgentTranscriptStore = AgentTranscriptStore(),
        onPin: @MainActor @escaping (AgentTranscript) -> Void
    ) {
        self.init(
            gate: gate,
            pinned: pinned,
            onPin: onPin,
            discover: {
                // `.local` because ADR-0033 leaves no other supported value —
                // an operational fact, not a proof about this tab. A decoded
                // identity is restored with no filesystem resolution behind it.
                if identity.projectDirectory != nil {
                    return AgentProjectTranscripts.open(identity: identity, configHome: configHome)
                }
                return AgentTranscriptImporter.open(
                    agentKind: identity.agentKind,
                    executionPlan: .local,
                    configHome: configHome,
                    reportedSessionID: identity.sessionID
                )
            },
            refresh: { transcript, shouldCommit in
                AgentTranscriptOpener.refresh(
                    transcript, store: store, projectDirectory: identity.projectDirectory,
                    shouldCommit: shouldCommit
                )
            },
            watch: Self.watchTranscript,
            recoveryWatch: { url, onChange in
                let watcher = AgentTranscriptDirectoryWatcher(
                    rootURL: url,
                    matchesPath: { path in
                        (identity.agentKind != .antigravity
                            || path.split(separator: "/").contains { $0.lowercased() == identity.sessionID })
                            && AgentTranscriptImporter.matchesTranscriptFileName(
                                agentKind: identity.agentKind,
                                sessionID: identity.sessionID,
                                fileName: URL(fileURLWithPath: path).lastPathComponent
                            )
                    },
                    onChange: onChange
                )
                guard watcher.start() else { return nil }
                return { watcher.stop() }
            },
            recoveryWatchURL: AgentTranscriptImporter.transcriptSearchRoot(
                agentKind: identity.agentKind,
                configHome: configHome
            )
        )
    }

    private static let watchTranscript: WatchOperation = { url, onChange in
        // `.leadingEdge`, because the stream in `follow` coalesces but
        // does not rate-limit: it bounds how many renders run at once,
        // not how often one starts, so an actively-appending agent
        // would drive back-to-back full-window reads for the length of
        // its run. `.debounced` is the opposite failure — its restart
        // is unconditional, so the same stream postpones delivery for
        // as long as it lasts. The leading edge bounds the rate without
        // delaying the first event or starving under the last.
        let watcher = DocumentFileWatcher(
            url: url,
            coalescing: .leadingEdge,
            onChange: onChange
        )
        watcher.start()
        return { watcher.stop() }
    }
}
