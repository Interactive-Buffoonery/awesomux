import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI
import os

extension DocumentPaneView {

    var documentNotePresented: Binding<Bool> {
        Binding(
            get: { documentNoteSheetDoc != nil },
            set: { isPresented in
                if !isPresented {
                    documentNoteSheetDoc = nil
                    documentNoteSheetSnapshot = nil
                }
            }
        )
    }
    func restoreDocumentFocus() {
        // Same first-responder restore the popovers do: don't
        // leave the pane unfocused when the sheet goes away.
        // onDismiss covers every path (Esc, close button,
        // programmatic).
        if let nativeTextView = markdownNSTextView {
            nativeTextView.window?.makeFirstResponder(nativeTextView)
        }
    }

    @ViewBuilder func documentNoteEditor(allowsEditing: Bool) -> some View {
        if let noteDoc = documentNoteSheetDoc,
            let noteSnapshot = documentNoteSheetSnapshot
        {
            DocumentNoteSheet(
                note: noteDoc.documentNote,
                onAdd: { note in
                    let outcome = await addDocumentNote(note, doc: noteDoc, snapshot: noteSnapshot)
                    if outcome == .saved {
                        TerminalAccessibilityAnnouncer.announce(
                            String(
                                localized: "Document note added", comment: "VoiceOver announcement after adding the document note")
                        )
                    }
                    return outcome
                },
                onEdit: { id, newNote in
                    await editNote(id: id, newNote: newNote, noteDoc: noteDoc, noteSnapshot: noteSnapshot)
                },
                onSetStatus: { id, status in

                    await changeNoteStatus(id: id, status: status, noteDoc: noteDoc, noteSnapshot: noteSnapshot)
                },
                onDelete: { id in
                    let outcome = await deleteAnnotation(id: id, doc: noteDoc, snapshot: noteSnapshot)
                    if outcome == .saved {
                        TerminalAccessibilityAnnouncer.announce(
                            String(
                                localized: "Document note deleted",
                                comment: "VoiceOver announcement after deleting the document note")
                        )
                    }
                    return outcome
                },
                onClose: {
                    documentNoteSheetDoc = nil
                    documentNoteSheetSnapshot = nil
                },
                // `snapshot` is the banner-gated one above: a sheet
                // already open when the file outgrew the cap goes
                // read-only too, rather than committing against a
                // snapshot the disk no longer matches.
                allowsEditing: allowsEditing
            )
        }

    }

    private func editNote(id: String, newNote: String, noteDoc: RenderedDocument, noteSnapshot: MarkdownDocumentSnapshot) async
        -> AnnotationSaveOutcome
    {
        let outcome = await updateAnnotationPayload(
            id: id,
            payload: newNote,
            doc: noteDoc,
            snapshot: noteSnapshot
        )
        if outcome == .saved {
            TerminalAccessibilityAnnouncer.announce(
                String(
                    localized: "Document note updated",
                    comment: "VoiceOver announcement after editing the document note")
            )
        }
        return outcome
    }
    private func changeNoteStatus(
        id: String, status: PlanAnnotationStatus, noteDoc: RenderedDocument, noteSnapshot: MarkdownDocumentSnapshot
    ) async -> AnnotationSaveOutcome {
        let outcome = await setAnnotationStatus(
            id: id,
            status: status,
            doc: noteDoc,
            snapshot: noteSnapshot
        )
        if outcome == .saved {
            TerminalAccessibilityAnnouncer.announce(
                status == .resolved
                    ? String(
                        localized: "Document note resolved",
                        comment: "VoiceOver announcement after resolving the document note")
                    : String(
                        localized: "Document note reopened",
                        comment: "VoiceOver announcement after reopening the document note")
            )
        }
        return outcome

    }

}
extension DocumentPaneView {

    /// Slim chrome row above the document: the single whole-document note on
    /// the leading edge and the inline resolved filter on the trailing edge.
    func documentAnnotationBar(
        doc: RenderedDocument,
        annotationProjection: DocumentAnnotationProjection,
        snapshot: MarkdownDocumentSnapshot?
    ) -> some View {
        let documentNote = annotationProjection.documentNote
        let resolvedCount = annotationProjection.resolvedSpanCount
        let copyModeAvailable =
            pane.isEditable && DocumentCopyModePolicy.isAvailable(in: annotationProjection)
        let copyModeActive =
            pane.isEditable
            && DocumentCopyModePolicy.isActive(
                requested: isCopyMode,
                projection: annotationProjection
            )
        return HStack {
            if !copyModeActive && (pane.isEditable || documentNote != nil) {
                Button {
                    guard let snapshot else { return }
                    documentNoteSheetDoc = doc
                    documentNoteSheetSnapshot = snapshot
                } label: {
                    Label(
                        documentNote == nil ? "Add Document Note" : "Document Note",
                        systemImage: documentNote?.status == .resolved ? "checkmark.circle" : "note.text"
                    )
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(documentNote?.status == .resolved ? Color.awesoMux.text2 : Color.awesoMux.text)
                }
                .buttonStyle(.plain)
                .disabled(snapshot == nil)
                .help(documentNote == nil ? "Add a document note" : "Show document note")
                .accessibilityLabel(documentNoteAccessibilityLabel(documentNote))
            }
            Spacer()

            annotationFilter(copyModeAvailable: copyModeAvailable, resolvedCount: resolvedCount)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(Color.awesoMux.surface.chrome)
        // One announcement covers both toggle sites (bar button and context
        // menu): hiding removes pills and highlights across the whole
        // document, and VoiceOver hears nothing from the pixels changing.
        .onChange(of: hideResolved) { _, hidden in
            announceAnnotationVisibility(hidden: hidden)
        }
        .onChange(of: DocumentCopyModePolicy.isAvailable(in: annotationProjection)) { _, available in
            if !available {
                isCopyMode = false
            }
        }
    }

    private func announceAnnotationVisibility(hidden: Bool) {
        TerminalAccessibilityAnnouncer.announce(
            hidden
                ? String(
                    localized: "Resolved annotations hidden",
                    comment: "VoiceOver announcement when the resolved-annotations filter turns on")
                : String(
                    localized: "Resolved annotations shown",
                    comment: "VoiceOver announcement when the resolved-annotations filter turns off")
        )
    }
    @ViewBuilder private func annotationFilter(copyModeAvailable: Bool, resolvedCount: Int) -> some View {
        let copyModePresentation = DocumentCopyModePresentation(isCopyMode: isCopyMode)
        if copyModeAvailable {
            Toggle(isOn: $isCopyMode) {
                Label(
                    copyModePresentation.controlTitle,
                    systemImage: isCopyMode ? "checkmark.circle.fill" : "circle"
                )
                .awFont(AwFont.Interface.meta)
                .fontWeight(.medium)
                .foregroundStyle(
                    isCopyMode ? Color.awesoMux.accentOnChrome(.mauve) : Color.awesoMux.text2
                )
            }
            .toggleStyle(.button)
            .buttonStyle(.plain)
            .help(copyModePresentation.helpText)
        } else {
            Button {
                hideResolved.toggle()
            } label: {
                Label(
                    hideResolved ? "Show Resolved" : "Hide Resolved",
                    systemImage: hideResolved ? "eye" : "eye.slash"
                )
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(hideResolved ? Color.awesoMux.mauve : Color.awesoMux.text2)
            }
            .buttonStyle(.plain)
            .disabled(resolvedCount == 0 && !hideResolved)
            .help(resolvedAnnotationsHelpText(resolvedCount: resolvedCount))
            .accessibilityLabel("Hide resolved annotations")
            .accessibilityValue(hideResolved ? "On" : "Off")
            .accessibilityAddTraits(.isToggle)
        }

    }

    private func documentNoteAccessibilityLabel(_ note: PlanAnnotation?) -> String {
        guard let note else { return "Add document note" }
        return note.status == .open ? "Document note, open" : "Document note, resolved"
    }

    private func resolvedAnnotationsHelpText(resolvedCount: Int) -> String {
        if hideResolved { return "Show resolved annotations" }
        return resolvedCount == 0
            ? "No resolved inline annotations"
            : "Hide resolved annotations"
    }

    func errorView(message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.title)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(message)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .font(.callout)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}
