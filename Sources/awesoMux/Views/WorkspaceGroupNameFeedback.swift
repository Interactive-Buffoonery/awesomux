import DesignSystem
import SwiftUI

struct WorkspaceGroupNameFeedback: View {
    let draft: WorkspaceGroupNameDraft

    var body: some View {
        if let validation = draft.validationMessage {
            Text(validation)
                .awFont(AwFont.UI.label)
                .foregroundStyle(Color.aw.text2)
                .fixedSize(horizontal: false, vertical: true)
        } else if let feedback = draft.visualSanitizationFeedback {
            Label(feedback, systemImage: "info.circle")
                .awFont(AwFont.UI.label)
                .foregroundStyle(Color.aw.text2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
