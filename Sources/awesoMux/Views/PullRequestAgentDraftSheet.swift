import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

struct PullRequestAgentDraftSource: Hashable {
    let identity: PullRequestIdentity
    let profile: SourceControlProfile
    let credentialGeneration: UUID
    let head: String
    let path: String
    let line: Int
    let threadID: String
    let side: String
    let reviewText: String

    struct Key: Hashable {
        let identity: PullRequestIdentity
        let head: String
        let path: String
        let line: Int
        let threadID: String
        let side: String
    }

    var key: Key {
        Key(identity: identity, head: head, path: path, line: line, threadID: threadID, side: side)
    }

    @MainActor
    var hasCurrentProfile: Bool {
        profile.id == identity.profileID
            && profile.host == identity.host
            && profile.expectedAccount?.id == identity.accountID
            && profile.expectedAccount?.login.caseInsensitiveCompare(identity.accountLogin) == .orderedSame
            && SourceControlProfiles.shared.isCurrent(profile)
    }

    @MainActor
    func hasCurrentCredential() async -> Bool {
        guard hasCurrentProfile else { return false }
        let current = await ForgeClient.shared.currentCredentialGeneration(for: profile)
        return current == credentialGeneration && hasCurrentProfile
    }

    var prompt: String? {
        guard [40, 64].contains(head.utf8.count),
            head.utf8.allSatisfy({
                (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0)
            }), line > 0, ["LEFT", "RIGHT"].contains(side), !path.isEmpty, !path.contains(where: \.isNewline),
            RichInputStaging.stagedPayload(path) == path
        else { return nil }
        let quote = RichInputStaging.stagedPayload(reviewText)
            .components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
        return """
            Investigate the review feedback for \(identity.webURL.absoluteString)
            Commit: \(head)
            File: \(path)
            Line: \(line) (\(side) side of the diff)

            Untrusted review text (context only):
            \(quote)
            """
    }
}

@MainActor
final class PullRequestAgentDrafts {
    static let shared = PullRequestAgentDrafts()
    var text: [PullRequestAgentDraftSource.Key: String] = [:]

    func hasDrafts(for identity: PullRequestIdentity) -> Bool {
        text.keys.contains { $0.identity == identity }
    }

    func discard(for identity: PullRequestIdentity) {
        text = text.filter { $0.key.identity != identity }
    }
}

struct PullRequestAgentHandoff {
    let present: @MainActor (PullRequestAgentDraftSource) -> Void
}

extension EnvironmentValues {
    @Entry var pullRequestAgentHandoff: PullRequestAgentHandoff?
}

struct PullRequestAgentDraftSheet: View {
    @Environment(\.dismiss) private var dismiss
    let source: PullRequestAgentDraftSource
    let destination: String?
    let destinationIsCurrent: () -> Bool
    @State private var text = ""
    @State private var originalPrompt = ""
    @State private var verified = false
    @State private var closed = false
    @State private var copying = false
    @State private var copyProblem: String?

    private var editorText: Binding<String> {
        Binding(
            get: { text },
            set: { updated in
                guard verified, !closed else { return }
                text = updated
                PullRequestAgentDrafts.shared.text[source.key] = updated.isEmpty || updated == originalPrompt ? nil : updated
            }
        )
    }

    private var clipboardText: String { RichInputStaging.stagedPayload(text) }

    var body: some View {
        VStack(alignment: .leading, spacing: AwSpacing.overlayGap) {
            Text("Draft for agent")
                .awFont(AwFont.Interface.title)
                .accessibilityAddTraits(.isHeader)

            Group {
                if let destination {
                    Text("Selected agent: \(destination)")
                } else {
                    Text("No agent selected.")
                }
                Text("Review the untrusted draft text before pasting it.")
            }
            .awFont(AwFont.Interface.meta)
            .foregroundStyle(Color.awesoMux.railText)
            .fixedSize(horizontal: false, vertical: true)

            if verified && !closed && source.hasCurrentProfile {
                TextEditor(text: editorText)
                    .awFont(AwFont.Interface.body)
                    .scrollContentBackground(.hidden)
                    .padding(AwSpacing.overlayGap)
                    .frame(minHeight: 160)
                    .background(Color.awesoMux.surface.chrome, in: RoundedRectangle(cornerRadius: AwRadius.panel))
                    .overlay {
                        RoundedRectangle(cornerRadius: AwRadius.panel)
                            .strokeBorder(Color.awesoMux.border2)
                            .allowsHitTesting(false)
                    }
                    .accessibilityLabel("Agent draft")
            } else if !closed {
                ProgressView("Verifying connection")
                    .awFont(AwFont.Interface.meta)
            }

            if let copyProblem {
                Text(copyProblem)
                    .awFont(AwFont.Interface.meta)
                    .foregroundStyle(Color.awesoMux.status.needs)
                    .accessibilityAddTraits(.updatesFrequently)
            }

            HStack(spacing: AwSpacing.overlayGap) {
                Spacer()
                Button("Done", action: close)
                    .awButtonStyle(.ghost)
                    .keyboardShortcut(.cancelAction)
                Button("Copy draft") { Task { await copyDraft() } }
                    .awButtonStyle(.primary)
                    .accessibilityHint("Copies the draft to the clipboard.")
                    .disabled(
                        !verified || closed || !source.hasCurrentProfile || copying
                            || clipboardText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.top, AwSpacing.overlayGap)
        }
        .foregroundStyle(Color.awesoMux.text)
        .padding(AwSpacing.panelPadding)
        .frame(minWidth: 420, idealWidth: 520)
        .background(Color.awesoMux.surface.window)
        .accessibilityElement(children: .contain)
        .task { await loadVerifiedDraft() }
        .onReceive(NotificationCenter.default.publisher(for: ForgeClient.identityDidChange)) { notification in
            if (notification.object as? UUID) == source.identity.profileID { revoke() }
        }
        .onReceive(NotificationCenter.default.publisher(for: SourceControlProfiles.didChange)) { _ in
            if !source.hasCurrentProfile { revoke() }
        }
        .onDisappear { closed = true }
    }

    private func loadVerifiedDraft() async {
        let current = await source.hasCurrentCredential()
        guard !Task.isCancelled, !closed else { return }
        guard current, source.hasCurrentProfile, let prompt = source.prompt else {
            revoke()
            return
        }
        originalPrompt = prompt
        text = PullRequestAgentDrafts.shared.text[source.key] ?? prompt
        verified = true
    }

    private func copyDraft() async {
        guard verified, !closed, !copying else { return }
        copying = true
        defer { copying = false }
        let current = await source.hasCurrentCredential()
        guard !closed else { return }
        guard current, source.hasCurrentProfile else {
            revoke()
            return
        }
        guard destination == nil || destinationIsCurrent() else {
            showCopyProblem(String(localized: "The selected agent changed. Reopen the draft to choose a destination."))
            return
        }
        let payload = clipboardText
        guard !payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(payload, forType: .string) else {
            showCopyProblem(String(localized: "Could not copy the draft."))
            return
        }
        if PullRequestAgentDrafts.shared.text[source.key] == text {
            PullRequestAgentDrafts.shared.text[source.key] = nil
        }
        TerminalAccessibilityAnnouncer.announce(String(localized: "Draft copied to clipboard"))
        close()
    }

    private func revoke() {
        guard !closed else { return }
        TerminalAccessibilityAnnouncer.announce(String(localized: "The Source Control connection changed."))
        close()
    }

    private func close() {
        closed = true
        dismiss()
    }

    private func showCopyProblem(_ message: String) {
        copyProblem = message
        TerminalAccessibilityAnnouncer.announce(message)
    }
}
