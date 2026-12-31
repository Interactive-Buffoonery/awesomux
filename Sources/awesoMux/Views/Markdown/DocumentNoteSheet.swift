import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

struct DocumentNoteSheet: View {
    let note: PlanAnnotation?
    let onAdd: (String) async -> AnnotationSaveOutcome
    let onEdit: (String, String) async -> AnnotationSaveOutcome
    let onSetStatus: (String, PlanAnnotationStatus) async -> AnnotationSaveOutcome
    let onDelete: (String) async -> AnnotationSaveOutcome
    let onClose: () -> Void
    var allowsEditing = true

    @State private var isEditing: Bool
    @State private var draft: String
    @State private var submission = AnnotationSubmissionGate()
    @State private var recovery: AnnotationSaveOutcome?
    @State private var recoveryDraft: String?
    @State private var presentationID: UUID?

    init(
        note: PlanAnnotation?,
        onAdd: @escaping (String) async -> AnnotationSaveOutcome,
        onEdit: @escaping (String, String) async -> AnnotationSaveOutcome,
        onSetStatus: @escaping (String, PlanAnnotationStatus) async -> AnnotationSaveOutcome,
        onDelete: @escaping (String) async -> AnnotationSaveOutcome,
        onClose: @escaping () -> Void,
        allowsEditing: Bool = true
    ) {
        self.note = note
        self.onAdd = onAdd
        self.onEdit = onEdit
        self.onSetStatus = onSetStatus
        self.onDelete = onDelete
        self.onClose = onClose
        self.allowsEditing = allowsEditing
        _isEditing = State(initialValue: note == nil && allowsEditing)
        _draft = State(initialValue: note?.payload ?? "")
    }

    private var canSubmit: Bool {
        AnnotationSaveRecovery.canSubmitExistingAnnotation(
            isSubmitting: submission.isInFlight,
            outcome: recovery
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Color.awesoMux.border2)
            content
            if !isEditing, let recovery, recovery != .saved {
                recoveryNotice(recovery)
            }
        }
        .frame(width: 620)
        .disabled(submission.isInFlight)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Document note", comment: "Accessibility label for the document note sheet"))
        .onAppear { presentationID = UUID() }
        .onDisappear { presentationID = nil }
        // `isEditing` is `@State` seeded at init, so it does not follow
        // `allowsEditing` falling to false mid-edit (the file outgrew the size
        // cap while this sheet was open). Without this the editor stays live
        // with a working Submit that can only ever fail. Parking the terminal
        // outcome here rather than closing the editor keeps the typed draft on
        // screen and reachable via Copy Draft — the sheet already renders that
        // recovery affordance, so nothing new is invented for this case.
        .onChange(of: allowsEditing) { _, allowed in
            let next = AnnotationSaveRecovery.recovery(
                afterEditingAllowed: allowed,
                isEditing: isEditing,
                current: recovery
            )
            guard next != recovery else { return }
            recovery = next
            recoveryDraft = next == nil ? nil : draft
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("Document Note")
                .awFont(AwFont.Interface.title)
                .foregroundStyle(Color.awesoMux.text)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .disabled(submission.isInFlight)
            // Esc parity with the app's other sheets. While editing, the
            // editor's Cancel owns Esc (cancel the edit, not the sheet).
            .keyboardShortcut(isEditing ? nil : .cancelAction)
            .foregroundStyle(Color.awesoMux.text2)
            .help("Close document note")
            .accessibilityLabel("Close document note")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var content: some View {
        if isEditing {
            MultilineDocumentNoteEditor(
                title: note == nil ? "Add document note" : "Edit document note",
                draft: Binding(
                    get: { draft },
                    set: {
                        draft = $0
                        if recoveryDraft != nil { recoveryDraft = $0 }
                    }),
                submitTitle: note == nil ? "Add Note" : "Save Changes",
                onCancel: note == nil
                    ? onClose
                    : {
                        draft = note?.payload ?? ""
                        isEditing = false
                    },
                onSubmit: save,
                isSubmitting: submission.isInFlight,
                canSubmit: canSubmit,
                recovery: recovery,
                hasRecoveryDraft: recoveryDraft?.isEmpty == false,
                onCopyDraft: copyDraft
            )
        } else if let note {
            VStack(alignment: .leading, spacing: 16) {
                ScrollView {
                    Text(note.payload.isEmpty ? "(No note)" : note.payload)
                        .awFont(AwFont.Interface.body)
                        .foregroundStyle(Color.awesoMux.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(16)
                }
                // Bound the viewer: a sheet sizes to fitting content, and an
                // unbounded ScrollView collapses (or balloons) in that measure.
                .frame(minHeight: 160, maxHeight: 380)

                if allowsEditing {
                    Divider().overlay(Color.awesoMux.border2)
                    HStack(spacing: 10) {
                        Button("Delete", role: .destructive) {
                            submit {
                                await onDelete(note.id)
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(!canSubmit)

                        Spacer()

                        Button("Edit") {
                            draft = note.payload
                            isEditing = true
                        }
                        .buttonStyle(.bordered)

                        Button {
                            submit {
                                await onSetStatus(
                                    note.id,
                                    note.status == .open ? .resolved : .open
                                )
                            }
                        } label: {
                            Label(
                                note.status == .open ? "Resolve" : "Reopen",
                                systemImage: note.status == .open
                                    ? "checkmark.circle"
                                    : "arrow.uturn.backward.circle"
                            )
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color.awesoMux.mauve)
                        .disabled(!canSubmit)
                    }
                    .padding(16)
                }
            }
        } else {
            // Structurally unreachable now that the sheet captures its note at
            // open time; kept as a backstop so a future regression dead-ends
            // into a recoverable state instead of an empty shell.
            ContentUnavailableView {
                Label("Note Removed", systemImage: "note.text")
            } description: {
                Text("This document note was removed outside this pane.")
            } actions: {
                if allowsEditing {
                    Button("Add Note") {
                        draft = ""
                        isEditing = true
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.awesoMux.mauve)
                }
            }
            .frame(minHeight: 220)
        }
    }
}

extension DocumentNoteSheet {
    private func save() {
        let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        submit(draftToRecover: draft) {
            if let note {
                await onEdit(note.id, value)
            } else {
                await onAdd(value)
            }
        }
    }

    private func submit(
        draftToRecover: String? = nil,
        operation: @escaping () async -> AnnotationSaveOutcome
    ) {
        guard canSubmit, submission.begin() else { return }
        let activePresentation = presentationID
        Task {
            let outcome = await operation()
            guard let activePresentation, presentationID == activePresentation else { return }
            submission.finish()
            recovery = outcome == .saved ? nil : outcome
            recoveryDraft = (outcome == .copyOnly || outcome == .oversizeCopyOnly) ? draftToRecover : nil
            AnnotationSaveRecovery.announce(
                outcome,
                hasRecoverableDraft: draftToRecover != nil
            )
            if outcome == .saved {
                onClose()
            }
        }
    }

    private func copyDraft() {
        guard let recoveryDraft, !recoveryDraft.isEmpty else { return }
        AnnotationSaveRecovery.copyDraft(recoveryDraft)
    }

    private func recoveryNotice(_ outcome: AnnotationSaveOutcome) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider().overlay(Color.awesoMux.border2)
            Text(recoveryMessage(outcome))
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(Color.awesoMux.text2)
            if outcome == .copyOnly || outcome == .oversizeCopyOnly, recoveryDraft?.isEmpty == false {
                Button(
                    String(localized: "Copy Draft", comment: "Button to copy a document note draft after a save conflict"),
                    action: copyDraft
                )
                .buttonStyle(.bordered)
            }
        }
        .padding(16)
    }

    private func recoveryMessage(_ outcome: AnnotationSaveOutcome) -> String {
        switch outcome {
        case .reloadAndRetry:
            String(
                localized: "The document changed and has reloaded. Try the action again.",
                comment: "Document note recovery message after reloading a changed document")
        case .copyOnly:
            if recoveryDraft?.isEmpty != false {
                String(
                    localized: "The document note changed or was removed.",
                    comment: "Document note recovery message when no draft can be recovered")
            } else {
                String(
                    localized: "The document note changed or was removed. Copy your draft before closing.",
                    comment: "Document note recovery message when a draft can be copied")
            }
        case .copyAndReselect:
            String(localized: "Copy the draft before closing.", comment: "Document note recovery message when only copying is safe")
        case .oversizeCopyOnly:
            AnnotationSaveRecovery.oversizeMessage
        case .failed:
            String(localized: "The change was not saved.", comment: "Document note save failure message")
        case .saved:
            ""
        }
    }
}

private struct MultilineDocumentNoteEditor: View {
    let title: String
    @Binding var draft: String
    let submitTitle: String
    let onCancel: () -> Void
    let onSubmit: () -> Void
    let isSubmitting: Bool
    let canSubmit: Bool
    let recovery: AnnotationSaveOutcome?
    let hasRecoveryDraft: Bool
    let onCopyDraft: () -> Void

    @State private var isFocused = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .awFont(AwFont.Interface.label)
                .foregroundStyle(Color.awesoMux.text)
            AnnotationNoteTextView(
                text: $draft,
                isFocused: $isFocused,
                placeholder: String(
                    localized: "Write a note about the whole document…", comment: "Placeholder for the whole-document note editor"),
                accessibilityLabel: title,
                onSave: onSubmit
            )
            .frame(minHeight: 160, maxHeight: 320)
            .background(Color.awesoMux.surface.elevated, in: RoundedRectangle(cornerRadius: 7))
            .overlay {
                RoundedRectangle(cornerRadius: 7)
                    .stroke(isFocused ? Color.awesoMux.mauve : Color.awesoMux.border2, lineWidth: 1)
            }

            HStack {
                Text(String(localized: "Return inserts a new line · ⌘Return submits", comment: "Document note editor keyboard help"))
                    .awFont(AwFont.Interface.meta)
                    .foregroundStyle(Color.awesoMux.text3)
                Spacer()
                Button(String(localized: "Cancel", comment: "Button to cancel editing a document note"), action: onCancel)
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.awesoMux.text2)
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSubmitting)
                Button(submitTitle, action: onSubmit)
                    .buttonStyle(.borderedProminent)
                    .tint(Color.awesoMux.mauve)
                    .disabled(
                        !canSubmit
                            || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
            }

            if let recovery, recovery != .saved {
                VStack(alignment: .leading, spacing: 6) {
                    Text(recoveryMessage(recovery))
                        .awFont(AwFont.Interface.meta)
                        .foregroundStyle(Color.awesoMux.text2)
                    if recovery == .copyOnly || recovery == .oversizeCopyOnly, hasRecoveryDraft {
                        Button(
                            String(localized: "Copy Draft", comment: "Button to copy a document note editor draft after a save conflict"),
                            action: onCopyDraft
                        )
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
        .padding(16)
        .onAppear { isFocused = true }
    }

    private func recoveryMessage(_ outcome: AnnotationSaveOutcome) -> String {
        switch outcome {
        case .reloadAndRetry:
            String(
                localized: "The document changed and has reloaded. Save again to retry.",
                comment: "Document note editor recovery message after reloading a changed document")
        case .copyOnly:
            if hasRecoveryDraft {
                String(
                    localized: "The document note changed or was removed. Copy your draft before closing.",
                    comment: "Document note editor recovery message when a draft can be copied")
            } else {
                String(
                    localized: "The document note changed or was removed.",
                    comment: "Document note editor recovery message when no draft can be recovered")
            }
        case .copyAndReselect:
            String(localized: "Copy your draft before closing.", comment: "Document note editor recovery message when only copying is safe")
        case .oversizeCopyOnly:
            AnnotationSaveRecovery.oversizeMessage
        case .failed:
            String(localized: "The draft was not saved.", comment: "Document note editor save failure message")
        case .saved:
            ""
        }
    }
}
