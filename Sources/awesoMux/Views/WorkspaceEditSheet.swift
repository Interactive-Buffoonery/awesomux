import AwesoMuxCore
import DesignSystem
import SwiftUI

struct WorkspaceEditSheet: View {
    let title: String
    let onCancel: () -> Void
    let onSave: (String) -> Void
    @State private var draftTitle: String
    @FocusState private var isTitleFocused: Bool

    init(
        title: String,
        onCancel: @escaping () -> Void,
        onSave: @escaping (String) -> Void
    ) {
        self.title = title
        self.onCancel = onCancel
        self.onSave = onSave
        _draftTitle = State(initialValue: title)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Rename '\(title)'")
                .dialogTitle()

            Text("Name")
                .awFont(AwFont.Interface.label)
                .foregroundStyle(Color.awesoMux.railText)

            TextField("Workspace name", text: $draftTitle)
                .dialogField()
                .autocorrectionDisabled(true)
                .focused($isTitleFocused)
                .accessibilityLabel("Workspace name")
                .onSubmit(save)

            HStack {
                Spacer()

                Button("Cancel", role: .cancel) {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)
                .awButtonStyle(.ghost)

                let saveButton = Button("Save") {
                    save()
                }
                .keyboardShortcut(.defaultAction)
                .awButtonStyle(.primary)
                .disabled(trimmedTitle.isEmpty)

                if trimmedTitle.isEmpty {
                    saveButton
                        .accessibilityHint("Enter a workspace name to enable Save")
                } else {
                    saveButton
                }
            }
        }
        .dialogSurface(width: 420)
        .accessibilityLabel("Rename Workspace")
        .onAppear {
            isTitleFocused = true
        }
    }

    private var trimmedTitle: String {
        SessionStore.sanitizedTitle(draftTitle)
    }

    private func save() {
        guard !trimmedTitle.isEmpty else {
            return
        }

        guard trimmedTitle != title else {
            onCancel()
            return
        }

        onSave(trimmedTitle)
    }
}
