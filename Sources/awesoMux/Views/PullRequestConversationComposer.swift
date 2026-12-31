import AwesoMuxCore
import DesignSystem
import SwiftUI

struct PullRequestConversationComposer: View {
    let context: PullRequestConversationContext
    let key: PullRequestConversationDrafts.Key
    let title: String
    let submitLabel: String
    let allowEmpty: Bool
    var canPost = true
    let action: (PullRequestConversationDrafts.Draft) -> PullRequestConversationAction

    @State private var preview = false
    @State private var confirmDiscard = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        if let draft = context.drafts[key] {
            VStack(alignment: .leading, spacing: 9) {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        headingTitle
                        Spacer(minLength: 4)
                        previewButton
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        headingTitle
                        previewButton
                    }
                }
                if preview {
                    PullRequestMarkdown(source: draft.text, trustedHost: context.pullRequest.host)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if !isEnabled {
                    // Keep the editor's space without exposing its AppKit text view behind Changes.
                    Color.clear.frame(minHeight: 110).padding(6)
                } else {
                    PullRequestDraftEditor(
                        text: Binding(
                            get: { context.drafts[key]?.text ?? "" },
                            set: { context.drafts.setText($0, for: key) }
                        )
                    )
                    .accessibilityLabel(title)
                    .disabled(isSending(draft))
                }

                if case .conflict(let latest) = draft.phase {
                    conflict(latest)
                }
                PullRequestConversationFeedback(context: context, key: key, includesUncertain: false)
                postingIdentity(draft)
                if case .uncertain = draft.phase {
                    EmptyView()
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) { buttons(draft) }
                            .fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 6) { buttons(draft) }
                    }
                }
            }
            .padding(10)
            .background(Color.awesoMux.surface.chrome, in: RoundedRectangle(cornerRadius: AwRadius.button))
            .confirmationDialog(String(localized: "Discard this draft?"), isPresented: $confirmDiscard) {
                Button(String(localized: "Discard Draft"), role: .destructive) { context.drafts.discard(key) }
                Button(String(localized: "Keep Editing"), role: .cancel) {}
            }
        }
    }

    private var headingTitle: some View {
        Text(title)
            .awFont(AwFont.Interface.label)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }

    private var previewButton: some View {
        Button(preview ? String(localized: "Edit Markdown") : String(localized: "Preview")) {
            preview.toggle()
        }
        .awButtonStyle(.link, wraps: true)
    }

    private func conflict(_ latest: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(String(localized: "The description changed on GitHub."), systemImage: "exclamationmark.circle")
                .awFont(AwFont.Interface.label)
                .foregroundStyle(Color.awesoMux.status.needs)
                .fixedSize(horizontal: false, vertical: true)
            DisclosureGroup(String(localized: "Latest description on GitHub")) {
                if latest.isEmpty {
                    Text(String(localized: "No description")).awFont(AwFont.Interface.meta)
                } else {
                    Text(latest)
                        .awFont(AwFont.Mono.meta)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Button(String(localized: "Continue with My Draft")) { context.drafts.acceptLatest(latest, for: key) }
                .awButtonStyle(.link, wraps: true)
        }
    }

    private func postingIdentity(_ draft: PullRequestConversationDrafts.Draft) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Posting as @\(context.pullRequest.accountLogin) on \(context.pullRequest.host)")
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(Color.awesoMux.railText)
                .fixedSize(horizontal: false, vertical: true)
            if let generation = context.credentialGeneration, generation != draft.credentialGeneration {
                Button(String(localized: "Confirm Posting Identity")) {
                    context.drafts.confirmCredential(generation, for: key)
                }
                .awButtonStyle(.link, wraps: true)
                .disabled(!context.drafts.canSend(draft.phase))
            }
        }
    }

    @ViewBuilder
    private func buttons(_ draft: PullRequestConversationDrafts.Draft) -> some View {
        Button(String(localized: "Cancel")) {
            if draft.text == draft.original {
                context.drafts.discard(key)
            } else {
                confirmDiscard = true
            }
        }
        .awButtonStyle(.link, wraps: true)
        .disabled(isSending(draft))

        Button(submitLabel) { context.submit(key, action: action) }
            .awButtonStyle(.primary, wraps: true)
            .disabled(!canSubmit(draft))
    }

    private func isSending(_ draft: PullRequestConversationDrafts.Draft) -> Bool {
        if case .sending = draft.phase { return true }
        return false
    }

    private func canSubmit(_ draft: PullRequestConversationDrafts.Draft) -> Bool {
        canPost
            && context.credentialGeneration == draft.credentialGeneration
            && context.drafts.canSend(draft.phase)
            && !context.drafts.hasInFlightWrites(for: context.pullRequest)
            && context.uncertainKey == nil
            && draft.text != draft.original
            && (allowEmpty || !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}

struct PullRequestConversationFeedback: View {
    let context: PullRequestConversationContext
    let key: PullRequestConversationDrafts.Key
    var includesUncertain = true

    @Environment(\.openURL) private var openURL
    @State private var acknowledge = false

    var body: some View {
        switch context.drafts[key]?.phase {
        case .sending:
            ProgressView(String(localized: "Sending to GitHub…")).controlSize(.small)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.circle")
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(Color.awesoMux.status.needs)
                .fixedSize(horizontal: false, vertical: true)
        case .uncertain(let possibleMatch, _) where includesUncertain:
            VStack(alignment: .leading, spacing: 6) {
                Text(
                    possibleMatch == nil
                        ? String(localized: "GitHub did not confirm this action. Check the conversation before trying again.")
                        : String(localized: "A comment on GitHub may match this draft. Check it before trying again.")
                )
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(Color.awesoMux.status.needs)
                .fixedSize(horizontal: false, vertical: true)
                Button(possibleMatch == nil ? String(localized: "Open Conversation on GitHub") : String(localized: "Open Possible Match")) {
                    openURL(possibleMatch ?? context.pullRequest.webURL)
                }
                .awButtonStyle(.link, wraps: true)
                if let message = context.drafts.acknowledgementErrors[key] {
                    Text(message).awFont(AwFont.Interface.meta).foregroundStyle(Color.awesoMux.status.needs)
                }
                Button(String(localized: "I Checked GitHub…")) { acknowledge = true }
                    .awButtonStyle(.link, wraps: true)
                    .disabled(context.credentialGeneration == nil)
            }
            .confirmationDialog(String(localized: "What happened on GitHub?"), isPresented: $acknowledge) {
                Button(String(localized: "GitHub Applied It")) { context.acknowledgeUncertain(key, applied: true) }
                Button(String(localized: "Allow Another Submission")) { context.acknowledgeUncertain(key, applied: false) }
                Button(String(localized: "Cancel"), role: .cancel) {}
            } message: {
                Text(String(localized: "Only allow another submission if GitHub did not apply the first action."))
            }
        default:
            EmptyView()
        }
    }
}

struct PullRequestDraftEditor: View {
    @Binding var text: String
    var minimumHeight: CGFloat = 110
    var placeholder: String?
    var initiallyFocused = false
    @FocusState private var focused: Bool

    var body: some View {
        TextEditor(text: $text)
            .awFont(AwFont.Mono.meta)
            .scrollContentBackground(.hidden)
            .focused($focused)
            .task { if initiallyFocused { focused = true } }
            .frame(minHeight: minimumHeight)
            .overlay(alignment: .topLeading) {
                if text.isEmpty, let placeholder {
                    Text(placeholder)
                        .awFont(AwFont.Mono.meta)
                        .foregroundStyle(Color.awesoMux.railText)
                        .padding(.horizontal, 5)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .padding(6)
            .background(Color.awesoMux.surface.window, in: RoundedRectangle(cornerRadius: AwRadius.button))
            .overlay {
                RoundedRectangle(cornerRadius: AwRadius.button)
                    .strokeBorder(Color.awesoMux.border2)
                    .allowsHitTesting(false)
            }
            .awFocusRing(focused, cornerRadius: AwRadius.button, inset: -2)
    }
}
