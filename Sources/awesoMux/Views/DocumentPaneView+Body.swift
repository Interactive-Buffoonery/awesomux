import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI
import os

extension DocumentPaneView {

    @ViewBuilder
    var body: some View {
        let reloadTaskID = ReloadTaskID(
            fileURL: pane.fileURL,
            generation: reloadGeneration
        )
        let capturedReloadSource = reloadSource

        Group {
            if let result = loadResult {
                switch result {
                case let .loaded(_, snapshot):
                    loadedView(snapshot: snapshot)

                case let .rejected(reason):
                    errorView(message: Self.rejectionMessage(for: reason, pane: pane))

                case let .readError(message):
                    errorView(message: Self.readErrorMessage(message, pane: pane))
                }
            } else {
                ProgressView()
                    .accessibilityLabel("Loading document")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            onRegisterAnnotationDraftCapture? {
                guard nsPopover?.isShown == true, nsPopover?.behavior == .transient,
                    annotationDraft?.editor.hasInput == true
                else { return nil }
                return annotationDraft
            }
            switch loadResult {
            case .rejected, .readError: onDocumentUnavailable?()
            default: break
            }
        }
        .onChange(of: isCopyMode) { _, copying in
            onCopyModeChanged(copying)
            if copying {
                nsPopover?.close()
                nsPopover = nil
            }
            TerminalAccessibilityAnnouncer.announce(
                copying
                    ? String(
                        localized: "Copy mode enabled. Selecting text will not create comments.",
                        comment: "VoiceOver announcement when a Markdown document enters copy mode")
                    : String(
                        localized: "Review mode enabled. Selecting text can create comments.",
                        comment: "VoiceOver announcement when a Markdown document leaves copy mode")
            )
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: RemoteSnapshotStalePolicy.didChangeNotification)
        ) { notification in
            guard let change = notification.object as? RemoteSnapshotStalePolicy.Change,
                change.path == pane.fileURL.standardizedFileURL.path
            else { return }
            remoteStaleBannerKind = change.kind
            if Self.shouldReloadRemoteSnapshotCache(
                kind: change.kind,
                isShowingReadError: isShowingReadError
            ) {
                triggerReload()
            }
        }
        .onChange(of: pane.fileURL) { _, newURL in
            // Remount identity for remote snapshots is the tab id (see
            // `DocumentPaneContentIdentity`), not the cache path — so a
            // cache↔failure slot move updates `pane.fileURL` on the same
            // mount. Re-seed the banner from the policy for the new path,
            // and restart the vnode watcher onto that path: without this
            // it stays bound to the abandoned slot until a full remount
            // (same class of bug as the transcript-identity restart below).
            // Same-path refresh outcomes still arrive via
            // `didChangeNotification` above without changing `fileURL`.
            remoteStaleBannerKind = RemoteSnapshotStalePolicy.bannerKind(
                path: newURL.standardizedFileURL.path)
            startWatcher()
        }
        .onAppear {
            reloadCompletion = DocumentReloadCompletion()
            // No triggerReload() here: .task(id:) below already fires on
            // appearance, and a generation bump at this point cancels that
            // first task after its detached load has launched — a duplicate
            // full read+parse per mount, on what tab switching has made the
            // hot path.
            startWatcher()
        }
        .onChange(of: pane.agentTranscriptIdentity != nil) { _, _ in
            // A tab can become a transcript after it mounts: the reducer
            // backfills `agentTranscriptIdentity` onto the pane that already
            // holds this file URL, and the URL is this view's identity, so
            // nothing remounts and `onAppear` never fires again. The coalescing
            // mode below is chosen once when the watcher starts, so without
            // this restart such a tab keeps the debounced watcher it was given
            // as an ordinary document — which is exactly the starvation live
            // refresh exists to remove, on the one tab that just became
            // eligible for it.
            startWatcher()
        }
        .onDisappear {
            watcher?.stop()
            watcher = nil
            watcherReloadTask?.cancel()
            watcherReloadTask = nil
            watcherReloadGeneration += 1
            renderTask?.cancel()
            renderTask = nil
            reloadCompletion.invalidate()
            nsPopover?.close()
            nsPopover = nil
        }
        .task(id: reloadTaskID) {
            let snapshot = capturedReloadSource.flatMap {
                $0.generation == reloadTaskID.generation ? $0.snapshot : nil
            }
            if reloadSource?.generation == reloadTaskID.generation {
                reloadSource = nil
            }
            // Reuse the current document when the on-disk source is unchanged:
            // the build is a pure function of the source, so a remount seeded
            // from the tab cache (or a watcher wobble) skips the whole
            // attributed rebuild.
            let priorDoc = renderedDoc
            renderTask?.cancel()
            let task = Task.detached(priority: .userInitiated) {
                await DocumentLoader.loadAndRender(
                    load: {
                        snapshot.map {
                            guard let source = $0.source else {
                                return DocumentLoader.LoadResult.readError(
                                    "The file couldn’t be opened because it isn’t in the correct format.")
                            }
                            return .loaded(source: source, snapshot: $0)
                        }
                            ?? DocumentLoader.load(reloadTaskID.fileURL)
                    },
                    priorDocument: priorDoc,
                    render: { AttributedMarkdownBuilder.build($0) }
                )
            }
            renderTask = task
            let output = await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }

            guard let (result, doc) = output,
                !Task.isCancelled,
                reloadTaskID.fileURL == pane.fileURL,
                reloadTaskID.generation == reloadGeneration
            else { return }
            renderTask = nil

            // `guardedWrite`'s `.observedConflict` branch parks on this
            // generation, and the popover it is blocking is
            // `.applicationDefined` (non-transient) while submitting — so a
            // missed completion doesn't merely leak a task, it leaves the user
            // an undismissable popover. `defer` so no branch added below can
            // ever skip it, registered above the settle sleep so "every path
            // out of the task runs it" is true of the whole body rather than
            // only the part after the sleep.
            defer { reloadCompletion.complete(reloadTaskID.generation) }

            let decision = DocumentOversizePolicy.decide(
                result: result,
                hasPriorRender: renderedDoc != nil,
                isBannerShowing: showsOversizeBanner
            )
            if decision == .settle {
                // Hold a recovered read before promoting it to the protected
                // render. If the file crosses back over the cap inside the
                // window, the watcher bumps the generation, this task is
                // cancelled at the guard below, and what stays on screen is
                // still the last WHOLE render rather than a half-written
                // prefix that happened to be under cap when we looked.
                await DocumentOversizePolicy.settleWait()
                guard !Task.isCancelled,
                    reloadTaskID.fileURL == pane.fileURL,
                    reloadTaskID.generation == reloadGeneration
                else { return }
            }
            let path = pane.fileURL.standardizedFileURL.path
            guard decision != .retainRender else {
                // The bytes are still on disk and still real; only this viewer
                // declines to render them. Keep the last whole render — and
                // the reader's place in it — mounted under a banner instead of
                // replacing it with an error page.
                DocumentOversizePolicy.noteOversize(true, path: path)
                if !showsOversizeBanner {
                    showsOversizeBanner = true
                    // The banner is the only accessible signal: the rendered
                    // body is a single `.staticText` element, so nothing about
                    // the change is discoverable from the document itself.
                    //
                    // `.high` like every other state transition here
                    // (`announceWaitingForInput`, the workspace-closed and
                    // settings-error announcements): the trigger is an agent
                    // writing to the file, which is exactly when the sibling
                    // terminal is loudest, and `.medium` is queued and
                    // preemptible.
                    TerminalAccessibilityAnnouncer.announce(
                        DocumentOversizeBanner.accessibilityLabel(fileName: pane.title),
                        priority: .high
                    )
                }
                return
            }
            DocumentOversizePolicy.noteOversize(false, path: path)
            showsOversizeBanner = false
            renderedDoc = doc
            if isCopyMode,
                let doc,
                !DocumentCopyModePolicy.isAvailable(
                    in: DocumentAnnotationProjection(document: doc))
            {
                isCopyMode = false
            }
            loadResult = result
            // The watcher deliberately retains the captured scroll anchor for
            // every nil snapshot, because the over-cap case keeps the mounted
            // render and the reader's place in it. Every other nil — deleted,
            // unreadable, wrong extension, non-UTF-8 — lands here instead and
            // tears the document down to the error page, where the anchor is a
            // byte offset into a document that no longer exists. Left set it
            // survives in `@State`, and the next time the file comes back with
            // different content `MarkdownTextView` scrolls to it. Cleared here
            // rather than at the watcher so every caller is covered at once.
            switch result {
            case .loaded: break
            case .rejected, .readError:
                pendingScrollAnchor = nil
                onDocumentUnavailable?()
            }
            // Avoid invalidating the group on unchanged watcher reloads.
            // `sourceChanged` also reports errors to clear stale cache entries.
            //
            // Never cache size rejections, even on first load. Seeding a
            // remount with that error would prevent a retry after the file
            // shrinks. Skipping `noteRenderCompleted` is safe because it
            // does nothing without a source.
            if !result.isRejectedForSize,
                Self.sourceChanged(doc, priorDoc)
            {
                let sectionIndex = pane.generatedDocumentKind == .branchChanges ? doc.map(BranchDiffSectionIndex.init(document:)) : nil
                localSectionIndex = sectionIndex  // nil on failures so a stale index never outlives its document
                onRenderCompleted?(
                    DocumentTabMemory.Render(loadResult: result, renderedDoc: doc, sectionIndex: sectionIndex))
            }
            // Report the comment count only on a real render — an unreadable or
            // rejected file (doc == nil) is not "all comments resolved", so we
            // leave the tracker's prior count untouched (INT-683). A visible
            // notice intentionally survives such a transient read failure too:
            // nothing is reported, so nothing retracts it.
            if let doc {
                // The document note counts toward the all-resolved notice:
                // resolving it should feel the same as
                // resolving the last inline comment. `openAnnotationCount`
                // itself stays span-only for the inline affordances.
                let openDocumentNote = doc.documentNote?.status == .open ? 1 : 0
                onCommentCountChanged(doc.openAnnotationCount + openDocumentNote)
            }
            // Do NOT clear pendingScrollAnchor here — it must survive into this very
            // render so MarkdownTextView.updateNSView receives it and restores scroll
            // on the source change. The source-change gate there means a lingering
            // anchor can't cause a spurious re-scroll on later non-reload updates, and
            // each reload caller resets it (watcher → fresh offset, reset paths → nil).
        }
    }
}
