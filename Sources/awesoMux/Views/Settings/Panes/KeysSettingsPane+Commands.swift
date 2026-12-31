import AppKit
import AwesoMuxConfig
import Carbon.HIToolbox
import DesignSystem
import SwiftUI

/// Sheet request: `command == nil` creates, otherwise edits that command.
struct CustomCommandEditorRequest: Identifiable {
    let id = UUID()
    let command: CustomCommand?
}

/// Editor form for a custom command. Follows the `WorkspaceGroupCreateSheet`
/// form-sheet precedent: the Save gate lives here in the content (own Save
/// button, disabled until valid) rather than on any modal chrome.
struct CustomCommandEditorSheet: View {
    let editing: CustomCommand?
    let onCancel: () -> Void
    let onSave: (_ name: String, _ command: String) -> Void

    @State private var draftName: String
    @State private var draftCommand: String
    @FocusState private var isNameFocused: Bool

    init(
        editing: CustomCommand?,
        onCancel: @escaping () -> Void,
        onSave: @escaping (_ name: String, _ command: String) -> Void
    ) {
        self.editing = editing
        self.onCancel = onCancel
        self.onSave = onSave
        _draftName = State(initialValue: editing?.name ?? "")
        _draftCommand = State(initialValue: editing?.command ?? "")
    }

    var body: some View {
        let sanitizedName = CustomCommandStore.sanitizedName(draftName)
        let trimmedCommand = CustomCommandStore.trimmedCommand(draftCommand)
        let nameValidation = nameValidationMessage(sanitizedName: sanitizedName)
        let commandValidation = commandValidationMessage(trimmedCommand: trimmedCommand)
        let validation = nameValidation ?? commandValidation
        let canSave = validation == nil

        return VStack(alignment: .leading, spacing: 16) {
            Text(sheetTitle)
                .dialogTitle()

            VStack(alignment: .leading, spacing: 6) {
                Text("Name")
                    .awFont(AwFont.Interface.label)
                    .foregroundStyle(Color.awesoMux.text2)
                    .accessibilityHidden(true)

                TextField("Command name", text: $draftName)
                    .dialogField()
                    .autocorrectionDisabled(true)
                    .focused($isNameFocused)
                    .accessibilityLabel("Custom command name")
                    .accessibilityHint(
                        nameValidation ?? "",
                        isEnabled: nameValidation != nil
                    )
                    .onSubmit {
                        submit(
                            name: sanitizedName,
                            command: trimmedCommand,
                            canSave: canSave,
                            validation: validation
                        )
                    }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Command")
                    .awFont(AwFont.Interface.label)
                    .foregroundStyle(Color.awesoMux.text2)
                    .accessibilityHidden(true)

                TextField("Shell command", text: $draftCommand)
                    .dialogField()
                    .autocorrectionDisabled(true)
                    .awFont(AwFont.Mono.body)
                    .accessibilityLabel("Shell command")
                    .accessibilityHint(
                        commandValidation ?? "",
                        isEnabled: commandValidation != nil
                    )
                    .onSubmit {
                        submit(
                            name: sanitizedName,
                            command: trimmedCommand,
                            canSave: canSave,
                            validation: validation
                        )
                    }
            }

            if let validation {
                // Symbol + color so the error state doesn't rely on color
                // alone; the message is also attached to the offending field
                // as its accessibility hint above.
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .accessibilityHidden(true)
                    Text(validation)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .awFont(AwFont.Interface.label)
                .foregroundStyle(Color.awesoMux.red)
            }

            HStack {
                Spacer()

                Button("Cancel", role: .cancel) {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)
                .awButtonStyle(.ghost)

                Button("Save") {
                    submit(
                        name: sanitizedName,
                        command: trimmedCommand,
                        canSave: canSave,
                        validation: validation
                    )
                }
                .keyboardShortcut(.defaultAction)
                .awButtonStyle(.primary)
                .disabled(!canSave)
                // Conditional hint on one stable button identity — an
                // if/else over two button copies resets focus mid-edit.
                .accessibilityHint(
                    validation
                        ?? String(
                            localized: "Enter a name and a command to enable Save",
                            comment: "Fallback accessibility hint on the disabled custom-command Save button"
                        ),
                    isEnabled: !canSave
                )
            }
        }
        .dialogSurface(width: 480)
        .accessibilityLabel(sheetTitle)
        .onAppear {
            isNameFocused = true
        }
    }

    private var sheetTitle: String {
        editing == nil
            ? String(
                localized: "New Custom Command",
                comment: "Title of the sheet that creates a custom command"
            )
            : String(
                localized: "Edit Custom Command",
                comment: "Title of the sheet that edits an existing custom command"
            )
    }

    private func nameValidationMessage(sanitizedName: String) -> String? {
        guard sanitizedName.isEmpty else {
            return nil
        }
        return draftName.isEmpty
            ? String(
                localized: "Enter a name.",
                comment: "Validation message when the custom command name is empty"
            )
            : String(
                localized: "Enter a visible name.",
                comment: "Validation message when the custom command name has no visible characters"
            )
    }

    /// Mirrors every `CustomCommandStore.validated` command rule — the store
    /// re-checks on save, and a message missing here would surface as a
    /// disabled-looking Save with no explanation.
    private func commandValidationMessage(trimmedCommand: String) -> String? {
        if CustomCommandStore.commandHasEmbeddedNewline(draftCommand) {
            return String(
                localized: "Commands must be a single line — remove the line breaks.",
                comment: "Validation message when the custom command text contains embedded newlines"
            )
        }

        if CustomCommandStore.commandHasDisallowedScalar(draftCommand) {
            return String(
                localized: "Commands can't contain control or invisible characters.",
                comment:
                    "Validation message when the custom command text contains control, bidirectional-override, or other invisible characters"
            )
        }

        if CustomCommandStore.commandExceedsLengthCap(draftCommand) {
            return String(
                localized: "That command is too long — the limit is 4,096 bytes.",
                comment: "Validation message when the custom command text exceeds the stored-command length cap"
            )
        }

        if trimmedCommand.isEmpty {
            return String(
                localized: "Enter a command.",
                comment: "Validation message when the custom command text is empty"
            )
        }

        return nil
    }

    private func submit(
        name: String,
        command: String,
        canSave: Bool,
        validation: String?
    ) {
        guard canSave else {
            // Return-key submits give no visual response when rejected; speak
            // the reason so VoiceOver users aren't left with silence.
            if let validation {
                AccessibilityNotification.Announcement(validation).post()
            }
            return
        }
        onSave(name, command)
    }
}
