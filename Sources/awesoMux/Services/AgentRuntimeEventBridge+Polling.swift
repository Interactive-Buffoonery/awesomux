import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Darwin
import Foundation
import os

extension AgentRuntimeEventBridge {
    // MARK: - App activation

    func observeActivationState(initialIsAppActive: Bool?) {
        // Register observers BEFORE sampling `isActive` so a transition that
        // fires between the sample and the addObserver call cannot leave us
        // stuck with stale state.
        let center = notificationCenter
        let resignToken = center.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applicationDidResignActive()
            }
        }
        let activeToken = center.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applicationDidBecomeActive()
            }
        }
        activationObservers = [resignToken, activeToken]

        isAppActive = initialIsAppActive ?? NSApplication.shared.isActive
    }

    private func applicationDidResignActive() {
        guard isAppActive else { return }
        isAppActive = false
    }

    private func applicationDidBecomeActive() {
        guard !isAppActive else { return }
        isAppActive = true
        for (paneID, watch) in watches {
            // Source-less watch: a prior startSource / rebuildSource failed
            // (transient EMFILE, permissions race, etc.). Retry now that
            // we're foregrounded so the pane doesn't stay silent forever.
            guard watch.source != nil else {
                rebuildSource(for: paneID, resetOffset: false)
                continue
            }
            // If the file was rotated (deleted + replaced) while inactive, the
            // source's FD may point at an orphan inode if kqueue coalesced the
            // delete. Compare inodes and rebuild if they differ; otherwise
            // drain any bytes not already delivered by the source.
            guard let currentInode = AgentRuntimeEventFile.openForReading(at: watch.fileURL)?.inode else {
                var pathState = stat()
                if lstat(watch.fileURL.path, &pathState) != 0 {
                    if errno == ENOENT {
                        rebuildSource(for: paneID, resetOffset: true)
                    }
                } else if pathState.st_ino != watch.inode {
                    rebuildSource(for: paneID, resetOffset: true)
                }
                continue
            }
            if currentInode != watch.inode {
                rebuildSource(for: paneID, resetOffset: true)
                continue
            }
            pollRuntimeEvents(paneID: paneID)
        }
    }

    // MARK: - Reading

    func pollRuntimeEvents(paneID: TerminalPane.ID) {
        guard let watch = watches[paneID] else {
            return
        }

        guard let readHandle = AgentRuntimeEventFile.openForReading(at: watch.fileURL) else {
            diagnosticEventHandler(.runtimeEventFileUnavailable)
            watch.needsDrainRetry = true
            scheduleSourceRetry(for: paneID)
            return
        }
        watch.needsDrainRetry = false
        cancelSourceRetryIfUnneeded()

        guard readHandle.inode == watch.inode else {
            rebuildSource(for: paneID, resetOffset: true)
            return
        }

        if case let .captured(initialGeneration, bufferedEvent) = watch.initialSnapshotState {
            guard readHandle.generation == initialGeneration else {
                watch.initialSnapshotState = .pending
                rebuildSource(for: paneID, resetOffset: true)
                return
            }
            watch.initialSnapshotState = .complete
            if let bufferedEvent {
                watch.applyEvent(bufferedEvent)
            }
        }

        let currentSize = readHandle.size
        if currentSize > Self.maximumEventFileByteCount {
            truncateOversizedFile(watch, currentSize: currentSize, paneID: paneID)
            return
        }

        if currentSize < watch.offset {
            watch.offset = 0
            watch.trailingFragment = Data()
        }

        guard currentSize > watch.offset,
            let data = readHandle.readData(from: watch.offset)
        else {
            return
        }

        consume(data, for: watch)
    }
    private func truncateOversizedFile(_ watch: Watch, currentSize: UInt64, paneID: TerminalPane.ID) {
        Self.logger.notice(
            "agent runtime event file exceeded cap (\(currentSize, privacy: .public) bytes); truncating"
        )
        diagnosticEventHandler(.runtimeEventsDropped)
        let inodeChanged = recreateEventFile(at: watch.fileURL)
        watch.offset = 0
        watch.trailingFragment = Data()
        if inodeChanged {
            // Fallback path (unlink+create) rotated the inode out from
            // under the dispatch source — re-arm against the new file.
            rebuildSource(for: paneID, resetOffset: true)
        }
    }
    private func consume(_ data: Data, for watch: Watch) {
        watch.offset += UInt64(data.count)
        let (lines, remainder) = AgentRuntimeEventLineSplitter.extractCompleteLines(
            from: data,
            trailingFragment: watch.trailingFragment
        )
        watch.trailingFragment = remainder

        var rejectedAnyLine = false
        for line in lines where !line.isEmpty {
            guard let event = AgentRuntimeEvent.parse(data: line) else {
                rejectedAnyLine = true
                continue
            }
            watch.applyEvent(event)
        }
        // Coalesce per drain so a hostile/malformed dump cannot MainActor-storm
        // the diagnostic recorder with one event per line.
        if rejectedAnyLine {
            diagnosticEventHandler(.runtimeEventRejected)
        }
    }

    func eventFileURL(for paneID: TerminalPane.ID) -> URL {
        runtimeEventsDirectoryURL
            .appending(path: "\(paneID.uuidString).jsonl")
    }

    var runtimeEventsDirectoryURL: URL {
        runtimeEventsDirectoryURLOverride
            ?? SessionPersistence.supportDirectoryURL
            .appending(path: "runtime-events", directoryHint: .isDirectory)
    }

    func touchEventFile(at url: URL, logFailure: Bool = true) {
        guard AgentRuntimeEventFile.prepare(at: url) else {
            if logFailure {
                Self.logger.error(
                    "failed to prepare agent runtime event file safely: \(url.path, privacy: .public)"
                )
                diagnosticEventHandler(.runtimeEventFileUnavailable)
            }
            return
        }
    }

    /// Truncate the event file in place rather than unlink + recreate,
    /// so adapters that hold the file descriptor open across writes (the
    /// shipped helper opens per-write, but third-party adapters may not)
    /// keep writing to the same inode the bridge is watching. An
    /// unlink-and-create rotation would orphan their writes to a deleted
    /// inode and break the side-channel contract for compliant writers —
    /// and would also trip the .delete branch in `handleSourceEvent`.
    ///
    /// Returns true if the fallback path (unlink + create) ran, signalling
    /// the caller that the watching dispatch source must be re-armed.
    private func recreateEventFile(at url: URL) -> Bool {
        switch AgentRuntimeEventFile.truncate(at: url) {
        case .truncatedInPlace:
            return false
        case .rotationRequired:
            // Truncation could not validate our own file (missing, symlink
            // swapped in by a same-UID process, wrong owner, or a race).
            // Unlink + recreate from scratch and signal the caller to re-arm.
            deleteEventFile(at: url)
            touchEventFile(at: url)
            return true
        }
    }

    func deleteEventFile(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// Scan the runtime-events directory and delete files older than
    /// `staleEventFileAge`. Bounded by mtime so a second awesoMux process
    /// (worktree build, etc.) does not wipe the first process's live
    /// event files. The watch path keys files by paneID UUID so collision
    /// across processes is astronomically unlikely. Skips symlinks so a
    /// same-UID process can't plant a symlink with backdated mtime and
    /// trick the sweeper into unlinking the target.
    func sweepStaleEventFiles() {
        let directoryURL = runtimeEventsDirectoryURL
        guard FileManager.default.fileExists(atPath: directoryURL.path) else {
            return
        }
        guard
            let files = try? FileManager.default.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: [.contentModificationDateKey, .isSymbolicLinkKey, .isRegularFileKey]
            )
        else {
            return
        }

        let cutoff = Date().addingTimeInterval(-Self.staleEventFileAge)
        for fileURL in files where fileURL.pathExtension == "jsonl" {
            let values = try? fileURL.resourceValues(
                forKeys: [.contentModificationDateKey, .isSymbolicLinkKey, .isRegularFileKey]
            )
            guard values?.isSymbolicLink != true,
                values?.isRegularFile == true,
                let mtime = values?.contentModificationDate,
                mtime < cutoff
            else {
                continue
            }
            deleteEventFile(at: fileURL)
        }
    }
}
