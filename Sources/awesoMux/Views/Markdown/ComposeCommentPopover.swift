import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

// MARK: - ComposeCommentPopover

/// Popover for composing a new annotation on a selected text span.
/// The typed-intent picker chooses comment / replace / delete; the text
/// field holds a note, replacement text, or optional delete rationale.
struct ComposeCommentPopover: View {
    @Observable
    @MainActor
    final class Draft {
        var text = ""
        var intent: PlanAnnotationIntent = .comment

        var hasInput: Bool { !text.isEmpty || intent != .comment }
    }

    let onSave: (String, PlanAnnotationIntent) async -> AnnotationSaveOutcome
    let onCancel: () -> Void
    var onSubmissionChanged: (Bool) -> Void = { _ in }

    @State var draftState = Draft()
    @State private var submission = AnnotationSubmissionGate()
    @State private var recovery: AnnotationSaveOutcome?
    @State private var presentationID: UUID?
    @State private var isDraftFocused = false

    var placeholder: String {
        switch draftState.intent {
        case .comment: String(localized: "Add a note…", comment: "Placeholder for a new comment annotation")
        case .replace: String(localized: "Replacement text…", comment: "Placeholder for a replacement annotation")
        case .delete: String(localized: "Why remove? (optional)", comment: "Placeholder for an optional deletion rationale")
        }
    }

    /// Delete may carry an empty rationale; comment/replace need a payload.
    private var canSave: Bool {
        draftState.intent == .delete || !draftState.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canSubmit: Bool {
        AnnotationSaveRecovery.canSubmitNewAnnotation(
            hasValidDraft: canSave,
            isSubmitting: submission.isInFlight,
            outcome: recovery
        )
    }

    private func save() {
        guard canSubmit, submission.begin() else { return }
        let activePresentation = presentationID
        onSubmissionChanged(true)
        let intent = draftState.intent
        let value = draftState.text.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let outcome = await onSave(value, intent)
            guard let activePresentation, presentationID == activePresentation else { return }
            submission.finish()
            onSubmissionChanged(false)
            recovery = outcome == .saved ? nil : outcome
            AnnotationSaveRecovery.announce(outcome)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(String(localized: "NEW ANNOTATION", comment: "Heading for the new annotation popover"))
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color.awesoMux.mauve)
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 6)

            Divider()
                .padding(.horizontal, 12)

            VStack(alignment: .trailing, spacing: 6) {
                SettingsSegmented<PlanAnnotationIntent>(
                    options: [
                        .init(
                            value: .comment,
                            label: String(localized: "Comment", comment: "Annotation intent option"),
                            accessibilityLabel: String(
                                localized: "Comment annotation intent",
                                comment: "Accessibility label for the comment annotation intent option"
                            )
                        ),
                        .init(
                            value: .replace,
                            label: String(localized: "Replace", comment: "Annotation intent option"),
                            accessibilityLabel: String(
                                localized: "Replace annotation intent",
                                comment: "Accessibility label for the replace annotation intent option"
                            )
                        ),
                        .init(
                            value: .delete,
                            label: String(localized: "Delete", comment: "Annotation intent option"),
                            accessibilityLabel: String(
                                localized: "Delete annotation intent",
                                comment: "Accessibility label for the delete annotation intent option"
                            )
                        ),
                    ],
                    selection: $draftState.intent,
                    expandsToFill: true
                )
                .frame(maxWidth: .infinity)
                .awAccent(.mauve)

                AnnotationNoteTextView(
                    text: $draftState.text,
                    isFocused: $isDraftFocused,
                    placeholder: placeholder,
                    accessibilityLabel: String(
                        localized: "Annotation note",
                        comment: "Accessibility label for the new annotation note field"
                    ),
                    onSave: save
                )
                // Approximately matches TextField's four reserved 13-point lines.
                .frame(height: 76)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.awesoMux.mauve.opacity(0.4), lineWidth: 1)
                )
                // Auto-presented on selection: "now type your note" is the
                // expected next action, so put the caret there.
                .onAppear { isDraftFocused = true }

                if let recovery, recovery != .saved {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(recoveryMessage(recovery))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        if recovery == .copyAndReselect || recovery == .oversizeCopyOnly {
                            Button(String(localized: "Copy Draft", comment: "Button to copy a new annotation draft after a save conflict"))
                            {
                                AnnotationSaveRecovery.copyDraft(draftState.text)
                            }
                            .buttonStyle(.bordered)
                            .font(.system(size: 11))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                // Same Return contract and hint copy as DocumentNoteSheet, so
                // the two annotation composers can't teach opposite rules.
                Text(String(localized: "Return inserts a new line · ⌘Return submits", comment: "Document note editor keyboard help"))
                    .font(.system(size: 10))
                    .foregroundStyle(Color.awesoMux.text3)
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 8) {
                    Button(
                        String(localized: "Cancel", comment: "Button to cancel composing an annotation"),
                        role: .cancel,
                        action: onCancel
                    )
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                    .disabled(submission.isInFlight)

                    Button(action: save) {
                        Text(String(localized: "Save", comment: "Button to save a new annotation"))
                            .foregroundStyle(Color.awesoMux.status.onLoud)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.awesoMux.mauve)
                    // No .defaultAction here: plain Return types a newline in
                    // the note field; ⌘Return (the AppKit accept-chord bridge)
                    // is the submit path, popover-wide.
                    .disabled(!canSubmit)
                }
            }
            .padding(10)
        }
        .frame(width: 300)
        // NSPopover's vibrant material remaps the segmented control's translucent
        // `accentSoft` selected fill. Use an opaque backdrop, as `AwModalView` does,
        // so the same control keeps its Settings appearance.
        .background(Color.awesoMux.surface.chrome)
        .disabled(submission.isInFlight)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "New annotation", comment: "Accessibility label for the new annotation popover"))
        .onAppear { presentationID = UUID() }
        .onDisappear { presentationID = nil }
    }

    func recoveryMessage(_ outcome: AnnotationSaveOutcome) -> String {
        switch outcome {
        case .copyAndReselect:
            String(
                localized: "The document changed, so this selection is no longer safe. Copy the draft and select the text again.",
                comment: "New annotation recovery message for a stale selection")
        case .reloadAndRetry:
            String(
                localized: "The document changed and has reloaded. Save again to retry.",
                comment: "New annotation recovery message after reloading a changed document")
        case .copyOnly:
            String(localized: "Copy the draft before closing.", comment: "New annotation recovery message when only copying is safe")
        case .oversizeCopyOnly:
            AnnotationSaveRecovery.oversizeMessage
        case .failed:
            String(localized: "The draft was not saved.", comment: "New annotation save failure message")
        case .saved:
            ""
        }
    }
}
