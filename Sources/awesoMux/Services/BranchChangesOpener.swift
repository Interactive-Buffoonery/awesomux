import AwesoMuxCore
import Foundation
import SecureFileIO

// MARK: - Result types

/// A rendered branch diff ready to open in a document tab.
struct OpenedBranchChanges: Equatable, Sendable {
    /// The cache file to hand `openDocumentPane`. Regenerable storage — the
    /// identity, not this, is the tab's provenance.
    let fileURL: URL
    let identity: BranchChangesIdentity
    /// The exact source written to `fileURL`, so the caller can register the
    /// write with the self-write registry before the file watcher sees it. A
    /// refresh must not surface as somebody else's edit.
    /// Present only when this invocation wrote the shared cache slot. A second
    /// pane can legitimately reuse bytes written by a newer invocation; it must
    /// open the file without registering its own stale render as the file source.
    let source: String?
}

/// Everything that can stop a branch diff reaching the screen.
///
/// One case per thing the user could do about it. "Couldn't show the changes"
/// for all of them is a support ticket: several are fixable right now, and each
/// names a different fix.
enum BranchChangesFailure: Error, Equatable, Sendable {
    case remotePane
    case noRepository
    case unvalidatedRepository
    case noDefaultBranch
    case gitUnavailable
    case baseResolutionFailed
    case diffFailed(exitCode: Int32)
    case diffInvocationFailed
    case diffTimedOut
    case diffTooLarge
    case repositoryChanged
    case automaticComparisonChanged
    case cacheWriteFailed
    /// A newer invocation already claimed this render's cache slot, so it wrote
    /// nothing. Never surfaced: the newer run is the one the user is waiting on,
    /// and an alert here would report the command they pressed twice as broken.
    case superseded
    /// The pane went away while the diff ran. Raised by the command, not the
    /// opener — it is the only failure that is about awesoMux's own state
    /// rather than the repository's.
    case paneClosed
}

// MARK: - Opener

/// Resolves a base ref, runs one bounded `git diff`, renders it, and stores the
/// result in awesoMux's owner-only cache.
///
/// Deliberately not `@MainActor`: it spawns subprocesses and renders up to a
/// couple of MiB, so callers run this off the main actor and only touch the
/// store with the result.
///
/// **The subprocess gate is the whole security posture.** Not one command runs
/// unless `TerminalPathBarModel.validatedRepoRootPath` is non-nil, and every
/// invocation's working directory IS that validated root — never the pane's
/// working directory, never `repoRootPath` (which is set for any `.git` marker,
/// including an attacker-shaped one). `TerminalPathBarView` records why that
/// distinction exists.
struct BranchChangesOpener: Sendable {
    static let cacheDirectoryName = "branch-changes"

    /// Deliberately not a bare `.md` — see `GeneratedDocumentCache.fileNameSuffix`.
    static let fileNameSuffix = ".branch-changes.md"

    /// Ten seconds and 1 MiB. The Path Bar's five-second / 512 KB defaults are
    /// sized for a `git status` summary; a real diff exceeds both as a matter
    /// of course, so this needs its own bounds — and a diff that blows past
    /// them is reported as too large rather than shown half-finished.
    static let diffTimeout: Duration = .seconds(10)
    static let diffMaximumOutputBytes = 1024 * 1024

    /// The base refs tried in order, as full refnames. Full rather than short,
    /// so git can never resolve one as a path, and so the ladder cannot be
    /// shadowed by a local branch that happens to be named `origin/main`.
    static let baseRefLadder = [
        "refs/remotes/origin/main",
        "refs/remotes/origin/master",
        "refs/heads/main",
        "refs/heads/master",
    ]

    /// The ref namespaces `for-each-ref` is asked for. The `origin` namespace
    /// pattern is REQUIRED rather than an exact `refs/remotes/origin/HEAD`
    /// pattern: the symref target has to be present in the same result set for
    /// the ladder to confirm it exists, and an exact pattern's output cannot
    /// contain the row that would confirm it.
    static let refPatterns = [
        "refs/remotes/origin",
        "refs/heads/main",
        "refs/heads/master",
    ]

    static let originHeadRef = "refs/remotes/origin/HEAD"
    static let originPrefix = "refs/remotes/origin/"

    /// The cache-slot stand-in for a detached HEAD. A leading space is illegal
    /// in a refname, so no real branch can collide with it.
    static let detachedSlotMarker = " detached HEAD"

    let runner: any LocalGitCommandRunning
    let cache: GeneratedDocumentCache

    init(
        runner: any LocalGitCommandRunning = BoundedLocalGitCommandRunner(
            timeout: BranchChangesOpener.diffTimeout,
            maxOutputBytes: BranchChangesOpener.diffMaximumOutputBytes,
            localObjectsOnly: true
        ),
        cache: GeneratedDocumentCache = GeneratedDocumentCache(
            cacheDirectoryURL: GeneratedDocumentCache.supportDirectoryURL(
                named: BranchChangesOpener.cacheDirectoryName
            ),
            fileNameSuffix: BranchChangesOpener.fileNameSuffix
        )
    ) {
        self.runner = runner
        self.cache = cache
    }

    /// Whether `url` is a slot in the branch-changes cache.
    func contains(_ url: URL) -> Bool { cache.contains(url) }

    func schedulePruneUnreferenced(keeping referencedFileURLs: Set<URL>) {
        cache.schedulePruneUnreferenced(keeping: referencedFileURLs)
    }

    func pruneUnreferencedImmediately(keeping referencedFileURLs: Set<URL>) {
        cache.pruneUnreferencedImmediately(keeping: referencedFileURLs)
    }

    func completeWrite(at fileURL: URL) {
        cache.completeWrite(at: fileURL)
    }

    // MARK: Open

    /// - Parameter claimingSlot: Called with the cache slot key at the moment of
    ///   the write, inside the cache's write lock, and answering whether this
    ///   invocation is still the one entitled to that slot. `false` aborts the
    ///   write — the second half of the same bookend the HEAD re-read is the
    ///   first half of, and for the same reason: everything checked before a
    ///   ten-second subprocess is a fact about the past by the time the bytes
    ///   land. No default value on purpose; a gate that a call site can forget
    ///   to pass is a gate that is dead in production and green in tests.
    func open(
        session: TerminalSession,
        pane: TerminalPane,
        comparison: BranchChangesComparison = .branchAndEdits,
        expectedAutomaticCacheURL: URL? = nil,
        claimingSlot: @Sendable (String) -> Bool
    ) async -> Result<OpenedBranchChanges, BranchChangesFailure> {
        // The remote gate is re-asserted here even though the command checks it
        // on the main actor first. A pane's execution plan is the one input
        // that decides whether a local subprocess is meaningful at all, and a
        // gate that lives only at one call site is a gate the next call site
        // forgets.
        guard case .local = pane.executionPlan, pane.remotePresentationHost == nil else {
            return .failure(.remotePane)
        }

        let model = TerminalPathBarModel.make(pane: pane, session: session)
        guard model.repoRootPath != nil else { return .failure(.noRepository) }
        guard let validatedRoot = model.validatedRepoRootPath else {
            return .failure(.unvalidatedRepository)
        }
        let rootURL = URL(fileURLWithPath: validatedRoot, isDirectory: true)
        guard await redirectedGitDirectoryIsBoundToRoot(rootURL) else {
            return .failure(.unvalidatedRepository)
        }

        let baseRef: String
        if comparison == .workingTree {
            baseRef = "HEAD"
        } else {
            switch await resolveBaseRef(inDirectory: rootURL) {
            case .success(let resolved): baseRef = resolved
            case .failure(let failure): return .failure(failure)
            }
        }

        let context = ComparisonContext(rootURL: rootURL, validatedRoot: validatedRoot, gitBranch: model.gitBranch, baseRef: baseRef)
        return await open(
            context: context, comparison: comparison, expectedAutomaticCacheURL: expectedAutomaticCacheURL, claimingSlot: claimingSlot)
    }

    private struct ComparisonContext {
        let rootURL: URL
        let validatedRoot: String
        let gitBranch: String?
        let baseRef: String
    }

    private func open(
        context: ComparisonContext,
        comparison: BranchChangesComparison,
        expectedAutomaticCacheURL: URL?,
        claimingSlot: @Sendable (String) -> Bool
    ) async -> Result<OpenedBranchChanges, BranchChangesFailure> {
        let rootURL = context.rootURL
        let baseRef = context.baseRef
        let expectedHeadRef = context.gitBranch.map { "refs/heads/\($0)" } ?? "HEAD"
        guard
            let initialRepository = await repositorySnapshot(
                inDirectory: rootURL,
                baseRef: baseRef
            ),
            initialRepository.rootURL == rootURL.standardizedFileURL,
            initialRepository.headRef == expectedHeadRef
        else {
            return .failure(.repositoryChanged)
        }

        guard
            let identity = BranchChangesIdentity(
                gitBranch: context.gitBranch,
                baseRef: baseRef,
                repositoryName: rootURL.lastPathComponent
            )
        else {
            // Every component came from a validated repository root and a ref
            // this process just read, so reaching here means the repository's
            // own names are unrenderable. There is no honest tab to open.
            return .failure(.noRepository)
        }

        let slotKey = Self.cacheIdentityKey(
            validatedRepoRootPath: context.validatedRoot,
            gitBranch: context.gitBranch,
            baseRef: baseRef
        )
        if let expectedAutomaticCacheURL,
            cache.fileURL(cacheIdentityKey: slotKey).standardizedFileURL != expectedAutomaticCacheURL.standardizedFileURL
        {
            return .failure(.automaticComparisonChanged)
        }

        switch await readValidatedSnapshot(context: context, comparison: comparison, initialRepository: initialRepository) {
        case .success(let source):
            return write(source, slotKey: slotKey, identity: identity, claimingSlot: claimingSlot)
        case .failure(let failure): return .failure(failure)
        }
    }

    private func readValidatedSnapshot(
        context: ComparisonContext, comparison: BranchChangesComparison, initialRepository: RepositorySnapshot
    ) async -> Result<String, BranchChangesFailure> {
        let rootURL = context.rootURL
        let baseRef = context.baseRef
        let diff: Data
        let isTruncated: Bool
        switch await readDiff(rootURL: rootURL, baseRef: baseRef, comparison: comparison) {
        case .success(let result): (diff, isTruncated) = result
        case .failure(let failure): return .failure(failure)
        }

        // One immutable bookend covers all three claims the rendered document
        // makes: which checkout, which HEAD commit, and which base commit. A
        // branch name alone survives resets/rebases and every detached checkout;
        // a ref name alone also survives a concurrent fetch that moves the base.
        guard
            let finalRepository = await repositorySnapshot(
                inDirectory: rootURL,
                baseRef: baseRef
            ),
            finalRepository == initialRepository
        else {
            return .failure(.repositoryChanged)
        }

        guard !Task.isCancelled else { return .failure(.superseded) }
        return .success(LocalBranchChangesSnapshot.encode(diff: diff, isTruncated: isTruncated))
    }

    private func readDiff(
        rootURL: URL, baseRef: String, comparison: BranchChangesComparison
    ) async -> Result<(Data, Bool), BranchChangesFailure> {
        let diff: Data
        var isTruncated = false
        switch await runner.run(
            arguments: Self.diffArguments(baseRef: baseRef, comparison: comparison),
            inDirectory: rootURL
        ) {
        case .success(let data):
            diff = data
        case .outputTruncated(let data):
            diff = data
            isTruncated = true
        case .timedOut(outputTruncated: true):
            // The cap was already breached when the deadline fired. That is a
            // fact about the output the kill cannot retract, and for a caller
            // whose cap IS a size limit it is the answer — not a hang.
            return .failure(.diffTooLarge)
        case .timedOut:
            return .failure(.diffTimedOut)
        case .nonZeroExit(let code):
            return .failure(.diffFailed(exitCode: code))
        case .executableNotFound:
            return .failure(.gitUnavailable)
        case .spawnFailure, .outputNotDrained:
            return .failure(.diffInvocationFailed)
        }
        return .success((diff, isTruncated))
    }

    private func write(
        _ source: String, slotKey: String, identity: BranchChangesIdentity, claimingSlot: @Sendable (String) -> Bool
    ) -> Result<OpenedBranchChanges, BranchChangesFailure> {
        var wasSuperseded = false
        let written = cache.write(
            source,
            cacheIdentityKey: slotKey,
            skippingUnchanged: true,
            maximumExistingBytes: DocumentURLValidator.maxFileSizeBytes
        ) {
            let claimed = claimingSlot(slotKey)
            wasSuperseded = !claimed
            return claimed
        }
        guard let fileURL = written else {
            if wasSuperseded, let sharedFileURL = cache.existingFileURL(cacheIdentityKey: slotKey) {
                return .success(
                    OpenedBranchChanges(
                        fileURL: sharedFileURL,
                        identity: identity,
                        source: nil
                    )
                )
            }
            return .failure(wasSuperseded ? .superseded : .cacheWriteFailed)
        }
        return .success(
            OpenedBranchChanges(fileURL: fileURL, identity: identity, source: source)
        )
    }
}
