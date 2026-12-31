import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI
import os

extension DocumentPaneView {

    // MARK: - Annotation writes

    func insertAnnotation(
        span: Range<Int>,
        intent: PlanAnnotationIntent,
        payload: String,
        doc: RenderedDocument,
        snapshot: MarkdownDocumentSnapshot
    ) async -> AnnotationSaveOutcome {
        if SelectionSourceMapping.spanTouchesExistingMark(span, in: doc) {
            showNestedMarkAlert(span: span, doc: doc)
            return .failed
        }
        return await guardedWrite(
            observed: snapshot,
            conflictOutcome: .copyAndReselect
        ) { freshSource in
            PlanAnnotationWriter.insertingAnnotation(
                in: freshSource, span: span, author: .user, intent: intent, payload: payload
            )?.source
        }
    }

    /// One rejection message for the nested-annotation rule, shared by the
    /// compose pre-check and the insert path. When every overlapped mark is
    /// currently hidden by the resolved filter, say so — a rejection citing a
    /// mark the user cannot see reads as the tool malfunctioning.
    func showNestedMarkAlert(span: Range<Int>, doc: RenderedDocument) {
        let overlapped = Set(
            doc.runs.compactMap { run -> String? in
                guard let id = run.markID, let sourceRange = run.sourceRange,
                    sourceRange.overlaps(span)
                else { return nil }
                return id
            })
        let allHidden =
            hideResolved && !overlapped.isEmpty
            && overlapped.isSubset(of: doc.resolvedAnnotationIDs)
        showAlert(
            title: "Already Annotated",
            message: allHidden
                ? "The selected text overlaps a resolved annotation that is currently hidden. Turn off Hide Resolved to see it."
                : "The selected text overlaps an existing annotation. Annotations cannot be nested — deselect the marked region and try again."
        )
    }

    func updateAnnotationPayload(
        id: String,
        payload: String,
        doc: RenderedDocument,
        snapshot: MarkdownDocumentSnapshot
    ) async -> AnnotationSaveOutcome {
        await writeExistingAnnotation(id: id, doc: doc, snapshot: snapshot) { source in
            PlanAnnotationWriter.updatingAnnotation(id: id, in: source) {
                $0.payload = payload
            }
        }
    }

    func setAnnotationStatus(
        id: String,
        status: PlanAnnotationStatus,
        doc: RenderedDocument,
        snapshot: MarkdownDocumentSnapshot
    ) async -> AnnotationSaveOutcome {
        await writeExistingAnnotation(id: id, doc: doc, snapshot: snapshot) { source in
            PlanAnnotationWriter.updatingAnnotation(id: id, in: source) {
                $0.status = status
            }
        }
    }

    func addDocumentNote(
        _ note: String,
        doc: RenderedDocument,
        snapshot: MarkdownDocumentSnapshot
    ) async -> AnnotationSaveOutcome {
        guard
            let observed = AnnotationSaveRecovery.snapshotForNewDocumentNote(
                openedSnapshot: snapshot,
                currentSnapshot: currentSnapshot,
                currentDocument: renderedDoc
            )
        else { return .copyOnly }

        return await guardedWrite(
            observed: observed,
            conflictOutcome: .reloadAndRetry
        ) { freshSource in
            PlanAnnotationWriter.appendingDocumentAnnotation(
                in: freshSource, author: .user, payload: note
            )?.source
        }
    }

    func replyToAnnotation(
        id: String,
        reply: String,
        doc: RenderedDocument,
        snapshot: MarkdownDocumentSnapshot
    ) async -> AnnotationSaveOutcome {
        await writeExistingAnnotation(id: id, doc: doc, snapshot: snapshot) { source in
            PlanAnnotationWriter.appendingNote(
                to: id,
                in: source,
                author: .user,
                payload: reply
            )
        }
    }

    func deleteAnnotation(
        id: String,
        doc: RenderedDocument,
        snapshot: MarkdownDocumentSnapshot
    ) async -> AnnotationSaveOutcome {
        await writeExistingAnnotation(id: id, doc: doc, snapshot: snapshot) { source in
            PlanAnnotationWriter.removingAnnotation(id: id, in: source)
        }
    }

    private func writeExistingAnnotation(
        id: String,
        doc: RenderedDocument,
        snapshot: MarkdownDocumentSnapshot,
        writer: @escaping @Sendable (String) -> String?
    ) async -> AnnotationSaveOutcome {
        let observed: MarkdownDocumentSnapshot
        if let currentSnapshot,
            currentSnapshot != snapshot,
            AnnotationSaveRecovery.canRebind(
                annotationID: id,
                openedDocument: doc,
                currentDocument: renderedDoc
            )
        {
            observed = currentSnapshot
        } else if currentSnapshot == snapshot {
            observed = snapshot
        } else {
            return .copyOnly
        }

        return await guardedWrite(
            observed: observed,
            conflictOutcome: .reloadAndRetry,
            writer: writer
        )
    }

    func guardedWrite(
        observed: MarkdownDocumentSnapshot,
        conflictOutcome: AnnotationSaveOutcome,
        writer: @escaping @Sendable (String) -> String?
    ) async -> AnnotationSaveOutcome {
        guard pane.isEditable else {
            showReadOnlyAlert()
            return .failed
        }

        // The banner check belongs HERE, not only at the affordances that
        // `editableSnapshot` disables. The comment popovers are NSPopover
        // rootViews handed over imperatively, and their save closures capture
        // the snapshot BY VALUE when the popover opens — so one opened before
        // the file crossed the cap still holds a usable snapshot, and gating
        // presentation does nothing for it. Without this guard that save
        // reaches `commitObserved`, whose re-read now rejects the file for
        // size, which returns `.observedConflict`, which reloads back into the
        // banner and tells the user to try again: an unwinnable loop on the
        // exact scenario this feature exists for. Every write routes through
        // this function, so one guard closes all of them.
        //
        // A terminal outcome rather than an alert: the outcome is what the
        // popovers and the note sheet already render inline, and it is the
        // only shape that both disables their Save and keeps the typed draft
        // on screen with Copy Draft beside it. An alert would say the same
        // thing modally and leave the Save button live behind it.
        guard !showsOversizeBanner else { return .oversizeCopyOnly }

        let fileURL = pane.fileURL
        let reloadCompletion = reloadCompletion
        let result = await Task.detached(priority: .userInitiated) {
            MarkdownDocumentCommitter.commitObserved(
                at: fileURL,
                observed: observed,
                transform: writer
            )
        }.value

        return await finishAnnotationWrite(result, at: fileURL, reloadCompletion: reloadCompletion, conflictOutcome: conflictOutcome)
    }
    private func showReadOnlyAlert() {
        if pane.generatedDocumentKind == .agentTranscript {
            showAlert(
                title: String(
                    localized: "Read-Only Transcript",
                    comment: "Alert title when the user tries to annotate a generated agent transcript"),
                message: String(
                    localized:
                        "Agent transcripts are rendered from the session's log and cannot be edited.",
                    comment: "Alert body explaining why a generated agent transcript rejects an edit")
            )
        } else if pane.generatedDocumentKind == .branchChanges {
            showAlert(
                title: String(
                    localized: "Read-Only Diff",
                    comment: "Alert title when the user tries to annotate a generated branch diff"),
                message: String(
                    localized:
                        "Branch changes are rendered from the repository and cannot be edited.",
                    comment: "Alert body explaining why a generated branch diff rejects an edit")
            )
        } else if pane.remoteResourceIdentity != nil {
            showAlert(
                title: String(
                    localized: "Read-Only Snapshot",
                    comment: "Alert title when the user tries to annotate a remote Markdown snapshot"),
                message: String(
                    localized: "Remote Markdown snapshots cannot be edited in awesoMux yet.",
                    comment: "Alert body explaining why a remote Markdown snapshot rejects an edit")
            )
        } else {
            showAlert(
                title: String(
                    localized: "Read-Only Generated Document",
                    comment: "Alert title when a generated document has unknown provenance"),
                message: String(
                    localized: "This generated document cannot be edited.",
                    comment: "Alert body when a generated document has unknown provenance")
            )
        }

    }
    private func finishAnnotationWrite(
        _ result: MarkdownDocumentCommitResult, at fileURL: URL, reloadCompletion: DocumentReloadCompletion,
        conflictOutcome: AnnotationSaveOutcome
    ) async -> AnnotationSaveOutcome {
        switch result {
        case .committed(let newSource):
            Self.selfWriteRegistry.record(fileURL: fileURL, source: newSource)
            return .saved
        case .observedConflict, .inputTooLarge:
            guard !reloadCompletion.isInvalidated else { return .failed }
            if result == .observedConflict {
                pendingScrollAnchor = nil
            }
            let generation = triggerReload()
            guard await reloadCompletion.wait(for: generation) else { return .failed }
            return AnnotationSaveRecovery.outcome(
                afterReloading: result,
                conflictOutcome: conflictOutcome
            ) ?? .failed
        case .unreadable:
            showAlert(
                title: saveFailureTitle,
                message: String(
                    localized: "The document couldn't be read from disk.",
                    comment: "Save failure alert body when the file could not be re-read"))
        case .invalidEdit:
            showAlert(
                title: saveFailureTitle,
                message: String(
                    localized: "The annotation couldn't be saved. It may be too long, invalid, or duplicated.",
                    comment: "Save failure alert body when the annotation itself is rejected")
            )
        case .outputTooLarge:
            let cap = DocumentURLValidator.maxFileSizeMegabytes
            showAlert(
                title: saveFailureTitle,
                message: String(
                    localized: "The edited document would exceed the \(cap) MB size limit.",
                    comment: "Save failure alert body when the edit would push the file over the cap; the placeholder is whole megabytes"
                ))
        case .failed(let failure):
            showAlert(title: saveFailureTitle, message: failure.message)
        }
        return .failed
    }

    /// Shared so the four save-failure alerts cannot drift apart in wording,
    /// and so the title is localized once rather than at each call site.
    private var saveFailureTitle: String {
        String(localized: "Couldn't Save", comment: "Title of the alert shown when saving an annotation fails")
    }

    private func showAlert(title: String, message: String) {
        AppDialog.notice(title, message, in: NSApp.keyWindow)
    }

    /// Bumps the reload generation so the load `.task(id:)` re-fires. Deliberately
    /// does NOT nil `loadResult`/`renderedDoc`: keeping them set leaves the mounted
    /// `MarkdownTextView` in place so `updateNSView` swaps the new document in (and
    /// applies `scrollAnchorOffset`) instead of tearing the view down — which would
    /// flash the spinner and lose scroll position on every watcher reload. The load
    /// task reassigns both unconditionally when it completes. Each caller sets
    /// `pendingScrollAnchor` first (watcher → captured offset; reset paths → nil).
    @discardableResult
    func triggerReload(snapshot: MarkdownDocumentSnapshot? = nil) -> Int {
        renderTask?.cancel()
        renderTask = nil
        let generation = reloadGeneration + 1
        reloadSource = snapshot.map {
            ReloadSource(generation: generation, snapshot: $0)
        }
        reloadGeneration = generation
        return generation
    }
}
