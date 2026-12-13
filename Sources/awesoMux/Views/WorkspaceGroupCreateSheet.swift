import AwesoMuxCore
import DesignSystem
import SwiftUI

struct WorkspaceGroupCreateSheet: View {
    let existingGroupNames: [String]
    let onCancel: () -> Void
    let onCreate: (String) -> Void

    @State private var draftName = ""
    @State private var adjustmentAnnouncementGate = WorkspaceGroupNameAdjustmentAnnouncementGate()
    @FocusState private var isNameFocused: Bool

    var body: some View {
        let nameDraft = WorkspaceGroupNameDraft(
            typedName: draftName,
            existingGroupNames: existingGroupNames
        )

        return VStack(alignment: .leading, spacing: 16) {
            Text("New Workspace Group")
                .dialogTitle()

            Text("Name")
                .awFont(AwFont.UI.label)
                .foregroundStyle(Color.aw.text2)

            TextField(
                "Group name",
                text: Binding(
                    get: { draftName },
                    set: { draftName = WorkspaceGroupNameDraft.clampedInput($0) }
                )
            )
            .dialogField()
                .autocorrectionDisabled(true)
                .focused($isNameFocused)
                .accessibilityLabel("Workspace group name")
                .onSubmit { submit(nameDraft) }
                .onChange(of: draftName) { _, _ in
                    adjustmentAnnouncementGate.editingChanged()
                }

            WorkspaceGroupNameFeedback(draft: nameDraft)

            HStack {
                Spacer()

                Button("Cancel", role: .cancel) {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)
                .awButtonStyle(.ghost)

                Button("Create") {
                    submit(nameDraft)
                }
                .keyboardShortcut(.defaultAction)
                .awButtonStyle(.primary)
                .disabled(!nameDraft.canSubmit)
                // Conditional hint on one stable button identity — an if/else
                // over two button copies resets focus mid-edit.
                .accessibilityHint(
                    nameDraft.validationMessage ?? "Enter a workspace group name to enable Create",
                    isEnabled: !nameDraft.canSubmit
                )
            }
        }
        .dialogSurface(width: 420)
        .accessibilityLabel("New Workspace Group")
        .onAppear {
            isNameFocused = true
        }
    }

    private func submit(_ nameDraft: WorkspaceGroupNameDraft) {
        guard nameDraft.canSubmit else {
            return
        }

        adjustmentAnnouncementGate.announceIfNeeded(for: nameDraft)
        onCreate(nameDraft.sanitizedName)
    }
}
