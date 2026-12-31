import AwesoMuxConfig
import AwesoMuxCore
import Darwin
import Foundation
import SecureFileIO
import os

extension SessionPersistence {
    static func load(
        afterSnapshotOpen: () throws -> Void = {},
        afterCorruptedSnapshotValidation: () throws -> Void = {},
        generatedDocumentPrune: (SessionStore) -> Void = {
            scheduleGeneratedDocumentPrune(keeping: $0)
        }
    ) -> LoadResult {
        blockedRecoveryWarningID = nil
        lastRaisedRecoveryWarning = nil
        // Set before any early return: every exit below has inspected the path,
        // including the one where nothing is there to inspect.
        hasValidatedSnapshotOnDisk = true
        guard snapshotPathExists else {
            let store = SessionStore()
            generatedDocumentPrune(store)
            return LoadResult(store: store)
        }

        let data: Data
        var openedIdentity: SecureFileIdentity?
        do {
            let handle = try SecureFileReader.open(
                at: snapshotURL,
                symlinkPolicy: .rejectFinalComponent
            )
            openedIdentity = handle.identity
            guard handle.size <= UInt64(maxSnapshotBytes) else {
                throw SecureFileReadError.tooLarge
            }
            try afterSnapshotOpen()
            data = try handle.read(maximumBytes: maxSnapshotBytes)
        } catch SecureFileReadError.tooLarge {
            logger.error("session snapshot exceeds maximum supported size")
            return failedLoad(
                archiveResult: (
                    nil,
                    "oversized session snapshot was left untouched"
                ),
                protectedSnapshotIdentity: openedIdentity
            )
        } catch {
            logger.error("failed to read session snapshot: \(error.localizedDescription, privacy: .public)")
            return failedLoad(
                archiveResult: (
                    nil,
                    "session snapshot could not be read safely and was left untouched"
                ),
                protectedSnapshotIdentity: openedIdentity
            )
        }

        return decodeSnapshot(
            data, openedIdentity: openedIdentity, afterCorruptedSnapshotValidation: afterCorruptedSnapshotValidation,
            generatedDocumentPrune: generatedDocumentPrune)
    }

    private static func decodeSnapshot(
        _ data: Data, openedIdentity: SecureFileIdentity?, afterCorruptedSnapshotValidation: () throws -> Void,
        generatedDocumentPrune: (SessionStore) -> Void
    ) -> LoadResult {
        func invalidSnapshot() -> LoadResult {
            let archiveResult = archiveCorruptedSnapshot(
                data,
                expectedIdentity: openedIdentity,
                afterValidation: afterCorruptedSnapshotValidation
            )
            return failedLoad(
                archiveResult: archiveResult,
                protectedSnapshotIdentity: openedIdentity
            )

        }
        guard data.count <= maxSnapshotBytes else {
            logger.error("session snapshot exceeds maximum supported size: \(data.count, privacy: .public) bytes")
            return invalidSnapshot()
        }

        guard !data.isEmpty else {
            logger.error("session snapshot is empty")
            return invalidSnapshot()
        }

        // Reject pathologically nested JSON BEFORE decoding it. The recursive
        // `TerminalPaneLayout` decode would otherwise overflow the stack on a
        // deeply nested `split` chain — a SIGSEGV that bypasses the do/catch
        // below and crash-loops every launch. This linear byte scan is the
        // only check that can run safely ahead of the recursion.
        guard maxJSONNestingDepth(in: data) <= maxSnapshotNestingDepth else {
            logger.error("session snapshot nesting depth exceeds safe limit")
            return invalidSnapshot()
        }

        do {
            let snapshot = try SessionSnapshot.decode(from: data)
            let restored = SessionStore.restore(from: snapshot)
            guard !restored.sanitizationSummary.isEmpty else {
                guard let openedIdentity, snapshotPathMatches(openedIdentity) else {
                    return conflictedLoad(
                        store: restored.store,
                        openedData: data,
                        protectedSnapshotIdentity: openedIdentity
                    )
                }
                generatedDocumentPrune(restored.store)
                updateLastWrittenDigest(StableDataDigest(data: data))
                return LoadResult(store: restored.store, recoveryWarning: nil)
            }

            return loadSanitized(
                store: restored.store, summary: restored.sanitizationSummary, data: data, openedIdentity: openedIdentity,
                generatedDocumentPrune: generatedDocumentPrune)
        } catch {
            logger.error("failed to decode session snapshot: \(error.localizedDescription, privacy: .public)")
            return invalidSnapshot()
        }
    }

    private static func loadSanitized(
        store: SessionStore, summary: SessionRestoreSanitizationSummary, data: Data, openedIdentity: SecureFileIdentity?,
        generatedDocumentPrune: (SessionStore) -> Void
    ) -> LoadResult {
        // Something was adjusted (possibly only structural IDs) → preserve
        // the exact bytes we decoded before the cleaned state is allowed to
        // overwrite the live file.
        let archiveResult = archiveSanitizedOriginalSnapshot(
            data,
            expectedIdentity: openedIdentity
        )
        if archiveResult.error == nil,
            let openedIdentity,
            !snapshotPathMatches(openedIdentity)
        {
            return conflictedLoad(
                store: store,
                archiveResult: archiveResult,
                protectedSnapshotIdentity: openedIdentity
            )
        }
        updateLastWrittenDigest(StableDataDigest(data: data))

        // Structural-only adjustments (e.g. rewritten duplicate IDs) aren't
        // meaningful to explain, so archive silently — UNLESS archiving
        // failed, in which case we must surface the warning so its
        // `preventsInitialSave` guard stops the cleaned state from
        // overwriting the un-archived original.
        guard
            summary.hasUserVisibleAdjustments
                || archiveResult.url == nil
                || archiveResult.error != nil
        else {
            generatedDocumentPrune(store)
            return LoadResult(store: store, recoveryWarning: nil)
        }

        let result = LoadResult(
            store: store,
            recoveryWarning: SessionRecoveryWarning(
                kind: .sanitizedRestore(
                    summary: summary,
                    archivedSnapshotURL: archiveResult.url,
                    archiveError: archiveResult.error
                ),
                protectedSnapshotIdentity: openedIdentity
            )
        )
        if result.recoveryWarning?.preventsInitialSave == true {
            lastRaisedRecoveryWarning = result.recoveryWarning
            blockedRecoveryWarningID = result.recoveryWarning?.id
        } else {
            generatedDocumentPrune(store)
        }
        return result
    }
}
extension SessionPersistence {
    /// The app-authored files a restorable layout still points at, split by the
    /// cache that owns them. One walk, because both caches prune against the
    /// same layouts at the same moments and a second traversal would only give
    /// the two collectors somewhere to disagree.
    struct GeneratedDocumentReferences {
        var remoteMarkdownSnapshots: Set<URL> = []
        var agentTranscripts: Set<URL> = []
        var branchChanges: Set<URL> = []
    }

    private static let legacyPullRequestCache = GeneratedDocumentCache(
        cacheDirectoryURL: GeneratedDocumentCache.supportDirectoryURL(named: "pull-requests"),
        fileNameSuffix: ".pull-request.md"
    )

    static func scheduleGeneratedDocumentPrune(keeping store: SessionStore) {
        let transcriptStore = AgentTranscriptStore()
        let branchChanges = BranchChangesOpener()
        let cacheDirectoryURL =
            supportDirectoryURL
            .appending(path: "remote-markdown", directoryHint: .isDirectory)
        let references = generatedDocumentReferences(
            keeping: store,
            remoteMarkdown: RemoteMarkdownSnapshotFetcher(cacheDirectoryURL: cacheDirectoryURL),
            transcripts: transcriptStore,
            branchChanges: branchChanges
        )
        RemoteMarkdownSnapshotFetcher(cacheDirectoryURL: cacheDirectoryURL)
            .schedulePruneUnreferencedSnapshots(keeping: references.remoteMarkdownSnapshots)
        transcriptStore.schedulePruneUnreferenced(keeping: references.agentTranscripts)
        branchChanges.schedulePruneUnreferenced(keeping: references.branchChanges)
        legacyPullRequestCache.schedulePruneUnreferenced(keeping: [])
    }

    static func pruneGeneratedDocumentsForTesting(keeping store: SessionStore) {
        let transcriptStore = AgentTranscriptStore()
        let branchChanges = BranchChangesOpener()
        let references = generatedDocumentReferences(
            keeping: store,
            remoteMarkdown: RemoteMarkdownSnapshotFetcher(),
            transcripts: transcriptStore,
            branchChanges: branchChanges
        )
        RemoteMarkdownSnapshotFetcher()
            .pruneUnreferencedSnapshotsImmediately(keeping: references.remoteMarkdownSnapshots)
        transcriptStore.pruneUnreferencedImmediately(keeping: references.agentTranscripts)
        branchChanges.pruneUnreferencedImmediately(keeping: references.branchChanges)
        legacyPullRequestCache.pruneUnreferencedImmediately(keeping: [])
    }

    static func generatedDocumentReferences(
        keeping store: SessionStore,
        remoteMarkdown: RemoteMarkdownSnapshotFetcher = RemoteMarkdownSnapshotFetcher(),
        transcripts: AgentTranscriptStore = AgentTranscriptStore(),
        branchChanges: BranchChangesOpener = BranchChangesOpener()
    ) -> GeneratedDocumentReferences {
        var references = GeneratedDocumentReferences()
        for group in store.groups {
            for session in group.sessions {
                collectGeneratedDocumentURLs(
                    from: session.layout,
                    remoteMarkdown: remoteMarkdown,
                    transcripts: transcripts,
                    branchChanges: branchChanges,
                    into: &references
                )
            }
        }
        // Recently-closed layouts are restorable, so their tabs are still live
        // references. Pruning against open groups alone deletes the file a
        // reopened workspace's tab points at.
        for entry in store.recentlyClosed {
            collectGeneratedDocumentURLs(
                from: entry.layout,
                remoteMarkdown: remoteMarkdown,
                transcripts: transcripts,
                branchChanges: branchChanges,
                into: &references
            )
        }
        return references
    }

    private static func collectGeneratedDocumentURLs(
        from layout: TerminalPaneLayout,
        remoteMarkdown: RemoteMarkdownSnapshotFetcher,
        transcripts: AgentTranscriptStore,
        branchChanges: BranchChangesOpener,
        into references: inout GeneratedDocumentReferences
    ) {
        switch layout {
        case .pane:
            return
        case let .documentGroup(group):
            for tab in group.tabs where tab.pullRequestIdentity == nil {
                if let identity = tab.remoteResourceIdentity,
                    let siblingURLs = remoteMarkdown.snapshotFileURLs(for: identity)
                {
                    references.remoteMarkdownSnapshots.formUnion(siblingURLs)
                    references.remoteMarkdownSnapshots.insert(tab.fileURL)
                }
                // Same union of the two signals as the transcript arm below,
                // for the same reasons.
                if tab.branchChangesIdentity != nil || branchChanges.contains(tab.fileURL) {
                    references.branchChanges.insert(tab.fileURL)
                }
                if tab.agentTranscriptIdentity != nil || transcripts.contains(tab.fileURL) {
                    // The union of the two signals, because each covers the
                    // other's blind spot and both are on the safe side of the
                    // prune: directory membership still protects a tab whose
                    // provenance tolerant decode dropped, and declared
                    // provenance still protects a tab whose path the store no
                    // longer recognizes (a moved Application Support, a cache
                    // directory that failed validation). Over-keeping leaves a
                    // stale file; under-keeping deletes the file a live tab is
                    // showing.
                    references.agentTranscripts.insert(tab.fileURL)
                }
            }
        case let .split(split):
            collectGeneratedDocumentURLs(
                from: split.first,
                remoteMarkdown: remoteMarkdown,
                transcripts: transcripts,
                branchChanges: branchChanges,
                into: &references
            )
            collectGeneratedDocumentURLs(
                from: split.second,
                remoteMarkdown: remoteMarkdown,
                transcripts: transcripts,
                branchChanges: branchChanges,
                into: &references
            )
        }
    }

    /// The maximum `{`/`[` nesting depth in `data`. A single allocation-free
    /// byte pass that skips string contents (so braces inside titles or working
    /// directories don't inflate the count) and ignores escaped quotes. Used to
    /// reject pathologically nested snapshots before the recursive decode.
    nonisolated static func maxJSONNestingDepth(in data: Data) -> Int {
        var depth = 0
        var maxDepth = 0
        var inString = false
        var escaped = false
        for byte in data {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == 0x5C {  // backslash
                    escaped = true
                } else if byte == 0x22 {  // closing quote
                    inString = false
                }
                continue
            }
            switch byte {
            case 0x22:  // opening quote
                inString = true
            case 0x7B, 0x5B:  // { or [
                depth += 1
                maxDepth = max(maxDepth, depth)
            case 0x7D, 0x5D:  // } or ]
                // Clamp at 0: a malformed file with leading unbalanced closers
                // must not drive `depth` negative and undercount a later genuine
                // nesting run. Valid JSON is balanced, so this is a no-op
                // for it; malformed JSON fails the decode below regardless.
                if depth > 0 {
                    depth -= 1
                }
            default:
                break
            }
        }
        return maxDepth
    }
}
