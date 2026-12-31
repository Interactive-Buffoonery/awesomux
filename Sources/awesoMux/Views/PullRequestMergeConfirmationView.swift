import AwesoMuxCore
import DesignSystem
import SwiftUI

@MainActor @Observable
final class PullRequestMergePresentations {
    static let shared = PullRequestMergePresentations()

    struct CommitMessage {
        var title: String
        var body: String
        var enabled = true
    }

    private var commitDrafts: [PullRequestReviewDraftStore.Key: [PullRequestMergeMethod: CommitMessage]] = [:]

    func hasDraft(for identity: PullRequestIdentity? = nil) -> Bool {
        commitDrafts.keys.contains { identity == nil || $0.identity == identity }
    }

    func commitDraft(for target: PullRequestWriteTarget, method: PullRequestMergeMethod) -> CommitMessage? {
        commitDrafts[PullRequestReviewDraftStore.Key(target)]?[method]
    }

    func setCommitDraft(_ message: CommitMessage?, for target: PullRequestWriteTarget, method: PullRequestMergeMethod) {
        let key = PullRequestReviewDraftStore.Key(target)
        var messages = commitDrafts[key] ?? [:]
        messages[method] = message
        commitDrafts[key] = messages.isEmpty ? nil : messages
    }

    func discardDrafts(for identity: PullRequestIdentity) {
        outcomes.removeValue(forKey: identity)
        commitDrafts = commitDrafts.filter { $0.key.identity != identity }
    }

    private(set) var outcomes: [PullRequestIdentity: PullRequestMergeOutcome] = [:]
    private(set) var submitting: Set<PullRequestIdentity> = []

    func hasPending(for identity: PullRequestIdentity) -> Bool {
        switch outcomes[identity] {
        case .queued?, .pending?, .uncertain?: true
        default: false
        }
    }

    func needsCloseWarning(for identity: PullRequestIdentity? = nil) -> Bool {
        outcomes.contains { key, outcome in
            guard identity == nil || key == identity else { return false }
            switch outcome {
            case .pending, .uncertain: return true
            default: return false
            }
        }
    }

    func blocksClose(for identity: PullRequestIdentity? = nil) -> Bool {
        if let identity { return submitting.contains(identity) }
        return !submitting.isEmpty
    }

    func record(_ outcome: PullRequestMergeOutcome, for identity: PullRequestIdentity) {
        if case .merged = outcome { discardDrafts(for: identity) }
        outcomes[identity] = outcome
    }

    func clearRetryableOutcome(for identity: PullRequestIdentity) {
        switch outcomes[identity] {
        case .refused?, .leftQueue?: outcomes.removeValue(forKey: identity)
        default: break
        }
    }

    func submit(_ confirmation: PullRequestMergeConfirmation, action: PullRequestMergeAction) async throws
        -> PullRequestMergeOutcome
    {
        let identity = confirmation.target.identity
        guard submitting.insert(identity).inserted else { throw PullRequestWriteError.alreadySubmitting }
        defer { submitting.remove(identity) }
        let outcome = try await PullRequestMergeWriter.shared.submit(confirmation, action: action)
        record(outcome, for: identity)
        return outcome
    }

}

struct PullRequestMergeConfirmationView: View {
    let target: PullRequestWriteTarget
    let currentTarget: PullRequestWriteTarget?
    let unavailableConnection: Bool
    let inspectedRevision: Bool
    let onReviewChanges: () -> Void
    let onProviderUpdate: () -> Void
    let dismiss: () -> Void

    @Environment(\.openURL) var openURL
    @State var confirmation: PullRequestMergeConfirmation?
    @State var unavailable: PullRequestMergeUnavailable?
    @State var message: String?
    @State var busy = false
    @State private var didOpen = false
    @State var selectedMethod: PullRequestMergeMethod?
    @State var loadID = UUID()
    @State var presentations = PullRequestMergePresentations.shared
    @FocusState private var backFocused: Bool
    @AccessibilityFocusState var statusFocused: Bool

    var outcome: PullRequestMergeOutcome? { presentations.outcomes[target.identity] }
    var pending: Bool { presentations.hasPending(for: target.identity) }
    var hasCurrentConnection: Bool {
        currentTarget?.profile == target.profile && currentTarget?.credentialGeneration == target.credentialGeneration
    }

    var matchesRevision: Bool {
        guard hasCurrentConnection, let currentTarget else { return false }
        return !unavailableConnection && currentTarget.identity == target.identity
            && currentTarget.repositoryID == target.repositoryID && currentTarget.pullRequestID == target.pullRequestID
            && currentTarget.headOID == target.headOID
            && currentTarget.baseOID == target.baseOID && currentTarget.state == target.state
    }

    var writable: Bool {
        !PullRequestReviewDraftStore.shared.hasPending(for: target.identity)
            && !PullRequestConversationDrafts.shared.hasInFlightWrites(for: target.identity)
    }

    var selectedOption: PullRequestMergeOption? {
        confirmation?.options.first { $0.method == selectedMethod }
    }

    var customMessage: PullRequestMergePresentations.CommitMessage? {
        guard let selectedMethod, let draft = presentations.commitDraft(for: target, method: selectedMethod), draft.enabled else {
            return nil
        }
        return draft
    }

    var messageError: String? {
        guard selectedOption?.acceptsCommitMessage == true, let message = customMessage else { return nil }
        if message.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return String(localized: "Enter a commit title.")
        }
        if message.title.contains(where: \.isNewline) || message.title.utf8.contains(0) {
            return String(localized: "Remove line breaks and null characters from the commit title.")
        }
        if message.title.utf8.count > 512 { return String(localized: "Shorten the commit title to 512 bytes or less.") }
        if message.body.utf8.contains(0) { return String(localized: "Remove null characters from the commit message.") }
        if message.body.utf8.count > 50_000 { return String(localized: "Shorten the commit message to 50,000 bytes or less.") }
        return nil
    }

    var closedStatus: String? {
        switch currentTarget?.state {
        case .merged?: Self.status(.merged(commitOID: nil))
        case .closed?: Self.description(.closed)
        default: nil
        }
    }

    private var heading: String {
        if closedStatus != nil || outcome != nil || unavailable != nil { return String(localized: "Merge status") }
        if confirmation?.kind == .queue { return String(localized: "Join merge queue") }
        return String(localized: "Merge pull request")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Button(action: dismiss) {
                    Label(String(localized: "Back"), systemImage: "chevron.left")
                }
                .awButtonStyle(.link)
                .focused($backFocused)
                .disabled(presentations.blocksClose(for: target.identity))

                Text(heading).awFont(AwFont.Interface.title).accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($statusFocused)
                if !hasCurrentConnection {
                    Text("The connection changed. Verify the account before continuing.")
                } else if unavailableConnection {
                    Text("Updates are paused. Check the connection or open the pull request on GitHub.")
                } else if let closedStatus {
                    Text(closedStatus).accessibilityAddTraits(.updatesFrequently)
                } else if let outcome {
                    Text(Self.status(outcome))
                        .accessibilityAddTraits(.updatesFrequently)
                } else if !inspectedRevision {
                    Text("The branch changed. Review the new push before continuing.")
                } else if let unavailable {
                    Text(Self.description(unavailable.reason))
                    if let observations = unavailable.observations {
                        providerObservations(observations)
                    }
                }
                if let message, closedStatus == nil || pending { Text(message) }
                if let confirmation, outcome == nil, hasCurrentConnection, closedStatus == nil {
                    confirmationFields(confirmation)
                }
                if busy { ProgressView().controlSize(.small).accessibilityLabel("Checking with GitHub") }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { actions }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 8) { actions }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(AwSpacing.panelPadding)
        }
        .onAppear {
            backFocused = true
            if !didOpen {
                didOpen = true
                if outcome == nil { performPreparation() }
            }
        }
        .onDisappear {
            loadID = UUID()
        }
    }
}
