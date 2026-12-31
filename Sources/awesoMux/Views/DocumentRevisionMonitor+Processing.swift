import AwesoMuxCore
import Foundation
import Observation

extension DocumentRevisionMonitor {
    // MARK: - Event processing

    func seedBaseline(tabID: DocumentPane.ID, fileURL: URL, epoch: Int) {
        Task { @MainActor [weak self] in
            let source = await Task.detached(priority: .utility) {
                DocumentLoader.readSnapshot(fileURL)?.source
            }.value
            guard let self, let source,
                var entry = self.entries[tabID],
                entry.epoch == epoch,
                entry.baseline == nil
            else { return }
            entry.baseline = source
            entry.lastSeenOnDisk = source
            self.entries[tabID] = entry
        }
    }

    /// FIFO-chains processing per path: rapid edits produce ordered commits,
    /// so an older read can never overwrite a newer result. `runEpoch` is
    /// captured here because `stopAll()` clears the chain — a task already
    /// past its `await previous` would otherwise outlive the stop.
    func enqueueProcess(path: String, reconcile: ReconcileRequest? = nil) {
        let previous = pathTasks[path]
        let expectedRunEpoch = runEpoch
        pathTasks[path] = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            guard !Task.isCancelled, self.runEpoch == expectedRunEpoch else {
                // A cancelled reconcile must release its baseline hold, or
                // noteRenderCompleted stays suppressed for the tab forever.
                if let reconcile {
                    self.pendingReconcileTabIDs.remove(reconcile.tabID)
                }
                return
            }
            await self.process(path: path, reconcile: reconcile, expectedRunEpoch: expectedRunEpoch)
        }
    }

    private func process(path: String, reconcile: ReconcileRequest?, expectedRunEpoch: Int) async {
        defer {
            if let reconcile {
                pendingReconcileTabIDs.remove(reconcile.tabID)
            }
        }
        // The selected tab's pipeline owns its own diff; the monitor only
        // targets it when explicitly reconciling a selection transition.
        // Iterating `tabs` (not the entries dictionary) keeps target order —
        // and therefore the announced title for same-file tabs — stable.
        let targetIDs = tabs.compactMap { tab -> DocumentPane.ID? in
            guard let entry = entries[tab.id], entry.sourcePath == path else { return nil }
            guard !isVisible(tab.id) || tab.id == reconcile?.tabID else { return nil }
            return tab.id
        }
        guard !targetIDs.isEmpty,
            let fileURL = entries[targetIDs[0]]?.fileURL
        else { return }

        let source = await Task.detached(priority: .userInitiated) {
            DocumentLoader.readSnapshot(fileURL)?.source
        }.value
        guard runEpoch == expectedRunEpoch else { return }
        // Deleted or unreadable content never indicates; the next readable
        // event diffs against the untouched baseline.
        guard let source else { return }

        let selfWrite = selfWriteContext(fileURL, source)
        if selfWrite?.isSelfWrite == true {
            // An awesoMux-authored write is content the user effectively
            // authored; advance baselines so it never counts in a later diff.
            for id in targetIDs {
                advance(tabID: id, path: path, to: source)
            }
            return
        }

        let pending = pendingChanges(for: targetIDs, path: path, source: source, reconcile: reconcile, priorSource: selfWrite?.source)
        guard !pending.isEmpty else { return }

        // Same-file tabs usually share a baseline; diff each unique old
        // source once instead of once per tab.
        let uniqueOlds = Array(Set(pending.map(\.old)))
        let diffByOld = await Task.detached(priority: .userInitiated) {
            Dictionary(
                uniqueKeysWithValues: uniqueOlds.map {
                    ($0, LineDiffCount.forExternalEdit(old: $0, new: source, isSelfWrite: false))
                }
            )
        }.value
        guard runEpoch == expectedRunEpoch else { return }

        recordChanges(pending, diffByOld: diffByOld, path: path, source: source, reconcile: reconcile)
    }

    private struct Pending {
        let tabID: DocumentPane.ID
        let epoch: Int
        let old: String
    }

    private func pendingChanges(
        for targetIDs: [DocumentPane.ID], path: String, source: String, reconcile: ReconcileRequest?, priorSource: String?
    ) -> [Pending] {
        var pending: [Pending] = []
        for id in targetIDs {
            guard let entry = entries[id] else { continue }
            // A reconcile bypasses the last-seen dedup and diffs against the
            // baseline captured at selection time: the pane's render may have
            // already advanced the live entry, and skipping here would let the
            // remount silently adopt the very edit reconcile exists to catch.
            let isReconcileTarget = reconcile?.tabID == id && reconcile?.epoch == entry.epoch
            guard isReconcileTarget || entry.lastSeenOnDisk != source else { continue }
            // A coalesced self-write + external edit diffs from the user's own
            // just-written source, matching the mounted pane's semantics.
            let baseline = isReconcileTarget ? reconcile?.capturedBaseline : entry.baseline
            guard let old = priorSource ?? baseline else {
                // First observation of this file for the tab: becomes the
                // baseline, never an indicator.
                advance(tabID: id, path: path, to: source)
                continue
            }
            pending.append(Pending(tabID: id, epoch: entry.epoch, old: old))
        }

        return pending
    }

    private func recordChanges(
        _ pending: [Pending], diffByOld: [String: LineDiffCount.ExternalEdit?], path: String, source: String, reconcile: ReconcileRequest?
    ) {
        var recordedTab: DocumentPane?
        for item in pending {
            // Commit-time validation: the tab must still exist with the same
            // pinned path and epoch — a stale async result for a closed or
            // in-place-replaced tab must not resurrect state.
            guard let entry = entries[item.tabID],
                entry.epoch == item.epoch,
                entry.sourcePath == path,
                let tab = tabs.first(where: {
                    $0.id == item.tabID && $0.fileURL.standardizedFileURL.path == path
                })
            else { continue }
            if let diff = diffByOld[item.old] ?? nil {
                indicators.record(diff, for: tab)
                monitorRecordedGenerations[tab.id] = indicators.indicator(for: tab)?.generation
                if recordedTab == nil || item.tabID == reconcile?.tabID {
                    recordedTab = tab
                }
            } else if source == item.old, !movedTabIDs.contains(item.tabID) {
                // Content returned exactly to what the user last saw; a stale
                // marker would claim changes that no longer exist. Clearing
                // the announce dedup lets a later re-edit back to the
                // previously announced content speak again.
                indicators.dismiss(for: tab)
                lastAnnouncedSource[path] = nil
            }
            advance(tabID: item.tabID, path: path, to: source, keepBaseline: true)
        }

        announceChange(recordedTab, path: path, source: source, reconcile: reconcile)
    }

    private func announceChange(_ recordedTab: DocumentPane?, path: String, source: String, reconcile: ReconcileRequest?) {
        // One announcement per genuine source transition per file. When the
        // same file is also the selected tab (a watcher event, not a
        // reconcile), the mounted pane's own pipeline announces instead.
        let isShownElsewhere = tabs.contains {
            isVisible($0.id) && $0.fileURL.standardizedFileURL.path == path
        }
        if let recordedTab,
            reconcile != nil || !isShownElsewhere,
            lastAnnouncedSource[path] != source,
            let indicator = indicators.indicator(for: recordedTab)
        {
            lastAnnouncedSource[path] = source
            announce(indicator.revision.accessibilityAnnouncement(documentTitle: recordedTab.title))
        }
    }

    func advance(tabID: DocumentPane.ID, path: String, to source: String, keepBaseline: Bool = false) {
        guard var entry = entries[tabID], entry.sourcePath == path else { return }
        if !keepBaseline {
            entry.baseline = source
        }
        entry.lastSeenOnDisk = source
        entries[tabID] = entry
    }
}
