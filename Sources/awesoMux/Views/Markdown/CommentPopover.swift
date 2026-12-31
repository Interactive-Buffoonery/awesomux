import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

// MARK: - Annotation handoff

/// The provider-aware handoff affordance projected by the document group. The
/// popover only presents this value; it does not inspect installation or runtime
/// state itself.
struct AnnotationHandoffPresentation {
    let title: String
    let isEnabled: Bool
    let unavailableDescription: String?
}

// MARK: - FullCommentPopover

/// Annotation view shown when the user clicks a `•••` pill on an existing
/// `<mark>` annotation. Sizes to its intrinsic content so short notes yield
/// short popovers.
struct FullCommentPopover: View {
    let displayNumber: Int
    let annotation: PlanAnnotation
    let quotedText: String
    let onEdit: (String) async -> AnnotationSaveOutcome
    let onDelete: () async -> AnnotationSaveOutcome
    let onSetStatus: (PlanAnnotationStatus) async -> AnnotationSaveOutcome
    let onReply: (String) async -> AnnotationSaveOutcome
    var allowsEditing: Bool = true
    var onSubmissionChanged: (Bool) -> Void = { _ in }
    /// The action uses the existing composer; this popover supplies only the
    /// selected annotation id and never stages bytes itself.
    var annotationHandoff: AnnotationHandoffPresentation?
    var onSendToAgent: (() -> Void)?

    private enum DraftField { case edit, reply }

    @State private var isEditing = false
    @State private var draft = ""
    @State private var replyDraft = ""
    @State private var submission = AnnotationSubmissionGate()
    @State private var recovery: AnnotationSaveOutcome?
    @State private var recoveryDraft: String?
    @State private var recoveryField: DraftField?
    @State private var presentationID: UUID?
    @State private var isEditFieldFocused = false

    private var isResolved: Bool { annotation.status == .resolved }

    private var canSubmit: Bool {
        AnnotationSaveRecovery.canSubmitExistingAnnotation(
            isSubmitting: submission.isInFlight,
            outcome: recovery
        )
    }

    private var headerLabel: String {
        var parts = ["NOTE \(displayNumber)"]
        switch annotation.intent {
        case .comment: break
        case .replace: parts.append("REPLACE")
        case .delete: parts.append("DELETE")
        }
        if annotation.author != .user {
            parts.append(annotation.author.rawValue.uppercased())
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: 4) {
                Text(headerLabel)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.aw.mauve)

                if isResolved {
                    Text("RESOLVED")
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.aw.mauve.opacity(0.18), in: Capsule())
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)

                if !isEditing && allowsEditing {
                    Button {
                        submit {
                            await onSetStatus(isResolved ? .open : .resolved)
                        }
                    } label: {
                        Image(systemName: isResolved ? "arrow.uturn.backward.circle" : "checkmark.circle")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
                    .disabled(!canSubmit)
                    .help(isResolved ? "Reopen" : "Mark resolved")
                    .accessibilityLabel(isResolved ? "Reopen annotation" : "Mark annotation resolved")

                    Button {
                        draft = annotation.payload
                        isEditing = true
                    } label: {
                        Image(systemName: "pencil")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
                    .accessibilityLabel("Edit annotation")

                    Button(role: .destructive) {
                        submit(operation: onDelete)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
                    .disabled(!canSubmit)
                    .accessibilityLabel("Delete annotation")
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 6)

            Divider()
                .padding(.horizontal, 12)

            // Quote section
            if !quotedText.isEmpty {
                HStack(spacing: 8) {
                    Rectangle()
                        .fill(Color.aw.mauve.opacity(0.5))
                        .frame(width: 2)
                    Text(quotedText)
                        .font(.system(size: 12))
                        .italic()
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)

                Divider()
                    .padding(.horizontal, 12)
            }

            // Note body / edit field
            if isEditing {
                VStack(alignment: .trailing, spacing: 6) {
                    AnnotationNoteTextView(
                        text: binding(for: .edit),
                        isFocused: $isEditFieldFocused,
                        placeholder: String(localized: "Note…", comment: "Placeholder for editing an annotation note"),
                        accessibilityLabel: String(
                            localized: "Edit annotation", comment: "Accessibility label for the annotation edit text area"),
                        onSave: saveEdit
                    )
                    .frame(height: 76)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.aw.mauve.opacity(0.4), lineWidth: 1)
                    )
                    // Entering edit mode means "type now" — a keyboard
                    // user shouldn't have to Tab into the field.
                    .onAppear { isEditFieldFocused = true }

                    HStack(spacing: 8) {
                        Button("Cancel") {
                            isEditing = false
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .font(.system(size: 12))
                        .disabled(submission.isInFlight)

                        Button("Save", action: saveEdit)
                            .buttonStyle(.borderedProminent)
                            .tint(Color.aw.mauve)
                            .font(.system(size: 12, weight: .medium))
                            .disabled(
                                !canSubmit
                                    || draft.trimmingCharacters(in: .whitespaces).isEmpty
                            )
                    }
                }
                .padding(10)
            } else {
                Text(annotation.payload.isEmpty ? "(no note)" : annotation.payload)
                    .font(.system(size: 13))
                    .foregroundStyle(isResolved ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            }

            if let annotationHandoff {
                Divider()
                    .padding(.horizontal, 12)
                VStack(alignment: .leading, spacing: 5) {
                    Button {
                        onSendToAgent?()
                    } label: {
                        Label(annotationHandoff.title, systemImage: "paperplane")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.aw.mauve)
                    .disabled(!annotationHandoff.isEnabled || onSendToAgent == nil)
                    .help(
                        annotationHandoff.unavailableDescription
                            ?? String(
                                localized: "Open the handoff composer for this annotation",
                                comment: "Help text for the annotation send-to-agent button"
                            )
                    )
                    .accessibilityHint(
                        Text(
                            annotationHandoff.unavailableDescription
                                ?? String(
                                    localized: "Opens the handoff composer with this annotation prioritized",
                                    comment: "Accessibility hint for the annotation send-to-agent button"
                                )
                        )
                    )

                    if let reason = annotationHandoff.unavailableDescription {
                        // The button's accessibilityHint above already speaks
                        // the same string; hide the caption from VoiceOver so
                        // the reason isn't announced twice (matches the send
                        // bar's caption in DocumentPaneSendBar).
                        Text(reason)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
            }

            // Thread notes
            if !annotation.notes.isEmpty {
                Divider()
                    .padding(.horizontal, 12)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(annotation.notes.enumerated()), id: \.offset) { _, note in
                        (Text(note.author == .user ? "you" : note.author.rawValue)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.aw.mauve)
                            + Text("  \(note.payload)")
                            .font(.system(size: 12)))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }

            // Reply field. Return submits, and the visible send button gives
            // switch/voice-control users a real target: a submit-only
            // field has no accessible "send" action.
            if allowsEditing && !isEditing {
                Divider()
                    .padding(.horizontal, 12)
                HStack(spacing: 6) {
                    AnnotationReplyTextField(text: binding(for: .reply), onSubmit: submitReply)
                    Button(action: submitReply) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 13))
                    }
                    .buttonStyle(.plain)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
                    .foregroundStyle(Color.aw.mauve)
                    .disabled(
                        !canSubmit
                            || replyDraft.trimmingCharacters(in: .whitespaces).isEmpty
                    )
                    .help(String(localized: "Send reply", comment: "Help text for the annotation reply button"))
                    .accessibilityLabel(String(localized: "Send reply", comment: "Accessibility label for the annotation reply button"))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
            }

            if let recovery, recovery != .saved {
                recoveryView(recovery)
            }
        }
        .frame(width: 300)
        .disabled(submission.isInFlight)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            String(
                localized:
                    "Comment \(displayNumber)\(isResolved ? String(localized: ", resolved", comment: "Resolved state suffix in an annotation accessibility label") : "")",
                comment: "Accessibility label for a numbered annotation")
        )
        .onAppear { presentationID = UUID() }
        .onDisappear { presentationID = nil }
    }

}
extension FullCommentPopover {
    private func saveEdit() {
        let trimmed = draft.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        submit(
            field: .edit,
            operation: {
                await onEdit(trimmed)
            },
            onSaved: {
                isEditing = false
            })
    }

    private func submitReply() {
        let trimmed = replyDraft.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        submit(
            field: .reply,
            operation: {
                await onReply(trimmed)
            },
            onSaved: {
                replyDraft = ""
            })
    }

    /// Copy Draft must copy what the field shows, including typing after the
    /// save failed.
    private func binding(for field: DraftField) -> Binding<String> {
        let text = field == .edit ? $draft : $replyDraft
        return Binding(
            get: { text.wrappedValue },
            set: {
                text.wrappedValue = $0
                if recoveryField == field { recoveryDraft = $0 }
            })
    }

    private func submit(
        field: DraftField? = nil,
        operation: @escaping () async -> AnnotationSaveOutcome,
        onSaved: @escaping () -> Void = {}
    ) {
        guard canSubmit, submission.begin() else { return }
        let activePresentation = presentationID
        onSubmissionChanged(true)
        Task {
            let outcome = await operation()
            guard let activePresentation, presentationID == activePresentation else { return }
            submission.finish()
            onSubmissionChanged(false)
            recovery = outcome == .saved ? nil : outcome
            recoveryField = (outcome == .copyOnly || outcome == .oversizeCopyOnly) ? field : nil
            recoveryDraft = recoveryField.map { binding(for: $0).wrappedValue }
            if outcome == .saved {
                onSaved()
            }
            AnnotationSaveRecovery.announce(
                outcome,
                hasRecoverableDraft: field != nil
            )
        }
    }

    @ViewBuilder
    private func recoveryView(_ outcome: AnnotationSaveOutcome) -> some View {
        Divider().padding(.horizontal, 12)
        VStack(alignment: .leading, spacing: 6) {
            Text(recoveryMessage(outcome))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            if outcome == .copyOnly || outcome == .oversizeCopyOnly, let recoveryDraft, !recoveryDraft.isEmpty {
                Button(String(localized: "Copy Draft", comment: "Button to copy an annotation draft after a save conflict")) {
                    AnnotationSaveRecovery.copyDraft(recoveryDraft)
                }
                .buttonStyle(.bordered)
                .font(.system(size: 11))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private func recoveryMessage(_ outcome: AnnotationSaveOutcome) -> String {
        switch outcome {
        case .reloadAndRetry:
            String(
                localized: "The document changed and has reloaded. Save again to retry.",
                comment: "Annotation save recovery message after reloading a changed document")
        case .copyOnly:
            if recoveryDraft?.isEmpty != false {
                String(
                    localized: "The annotation changed or was removed.",
                    comment: "Annotation save recovery message when no draft can be recovered")
            } else {
                String(
                    localized: "The annotation changed or was removed. Copy your draft before closing.",
                    comment: "Annotation save recovery message when a draft can be copied")
            }
        case .copyAndReselect:
            String(
                localized: "The selection is stale. Copy your draft and select the text again.",
                comment: "Annotation save recovery message for a stale selection")
        case .oversizeCopyOnly:
            AnnotationSaveRecovery.oversizeMessage
        case .failed:
            String(localized: "The draft was not saved.", comment: "Annotation save failure message")
        case .saved:
            ""
        }
    }

}
