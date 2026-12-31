import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension FullCommentPopover {
    @ViewBuilder
    func recoveryView(_ outcome: AnnotationSaveOutcome) -> some View {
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
