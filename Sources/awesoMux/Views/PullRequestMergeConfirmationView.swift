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

    @Environment(\.openURL) private var openURL
    @State private var confirmation: PullRequestMergeConfirmation?
    @State private var unavailable: PullRequestMergeUnavailable?
    @State private var message: String?
    @State private var busy = false
    @State private var didOpen = false
    @State private var selectedMethod: PullRequestMergeMethod?
    @State private var loadID = UUID()
    @State private var presentations = PullRequestMergePresentations.shared
    @FocusState private var backFocused: Bool
    @AccessibilityFocusState private var statusFocused: Bool

    private var outcome: PullRequestMergeOutcome? { presentations.outcomes[target.identity] }
    private var pending: Bool { presentations.hasPending(for: target.identity) }
    private var hasCurrentConnection: Bool {
        currentTarget?.profile == target.profile && currentTarget?.credentialGeneration == target.credentialGeneration
    }

    private var matchesRevision: Bool {
        guard hasCurrentConnection, let currentTarget else { return false }
        return !unavailableConnection && currentTarget.identity == target.identity
            && currentTarget.repositoryID == target.repositoryID && currentTarget.pullRequestID == target.pullRequestID
            && currentTarget.headOID == target.headOID
            && currentTarget.baseOID == target.baseOID && currentTarget.state == target.state
    }

    private var writable: Bool {
        !PullRequestReviewDraftStore.shared.hasPending(for: target.identity)
            && !PullRequestConversationDrafts.shared.hasInFlightWrites(for: target.identity)
    }

    private var selectedOption: PullRequestMergeOption? {
        confirmation?.options.first { $0.method == selectedMethod }
    }

    private var customMessage: PullRequestMergePresentations.CommitMessage? {
        guard let selectedMethod, let draft = presentations.commitDraft(for: target, method: selectedMethod), draft.enabled else {
            return nil
        }
        return draft
    }

    private var messageError: String? {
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

    private var closedStatus: String? {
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

                Text(heading).awFont(AwFont.UI.title).accessibilityAddTraits(.isHeader)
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

extension PullRequestMergeConfirmationView {

    @ViewBuilder
    private func confirmationFields(_ confirmation: PullRequestMergeConfirmation) -> some View {
        Text(confirmation.title)
            .awFont(AwFont.UI.label)
        providerObservations(confirmation.observations)
        Text("\(confirmation.headRef) → \(confirmation.baseRef)")
            .awFont(AwFont.Mono.meta)
            .foregroundStyle(Color.aw.railText)
        let identity = target.identity
        let profile = target.profile.name
        let host = identity.host
        let login = "@\(identity.accountLogin)"
        let repository = identity.repository
        let number = String(identity.number)
        let head = target.headOID
        let base = confirmation.baseRef
        Text("Base commit \(target.baseOID)")
            .awFont(AwFont.Mono.meta)
            .foregroundStyle(Color.aw.railText)
            .textSelection(.enabled)
        if confirmation.kind == .queue {
            Text("Queue \(repository) #\(number) at \(head) into \(base) on \(host) as \(login) (\(profile)).")
            if let method = confirmation.queueMethod {
                Text(method.title).foregroundStyle(Color.aw.railText)
            }
        } else {
            Text("Merge \(repository) #\(number) at \(head) into \(base) on \(host) as \(login) (\(profile)).")
            ViewThatFits(in: .horizontal) {
                methodPicker(confirmation)
                    .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Merge method")
                        .accessibilityHidden(true)
                    methodPicker(confirmation)
                        .labelsHidden()
                }
            }
            if let option = selectedOption, option.acceptsCommitMessage {
                Toggle(
                    String(localized: "Customize commit message"),
                    isOn: Binding(
                        get: { customMessage != nil },
                        set: { enabled in
                            let defaults = PullRequestMergePresentations.CommitMessage(
                                title: option.commitTitle ?? "", body: option.commitMessage ?? ""
                            )
                            var draft = presentations.commitDraft(for: target, method: option.method) ?? defaults
                            draft.enabled = enabled
                            let edited = draft.title != defaults.title || draft.body != defaults.body
                            presentations.setCommitDraft(enabled || edited ? draft : nil, for: target, method: option.method)
                        }
                    )
                )
                .disabled(!matchesRevision || busy)
                if let message = customMessage {
                    TextField(String(localized: "Commit title"), text: messageBinding(\.title, initial: message, option: option))
                        .disabled(busy)
                    Text("Commit message").awFont(AwFont.UI.meta)
                    TextEditor(text: messageBinding(\.body, initial: message, option: option))
                        .frame(minHeight: 70)
                        .accessibilityLabel("Commit message")
                        .disabled(busy)
                    if let messageError {
                        Text(messageError)
                            .awFont(AwFont.UI.meta)
                            .foregroundStyle(Color.aw.status.needs)
                    }
                } else {
                    Text("GitHub will use the repository’s default commit message.")
                }
            }
        }
        if !matchesRevision && inspectedRevision {
            Text("The branch changed. Review the new push before continuing.")
                .foregroundStyle(Color.aw.railText)
        }
        if !writable {
            Text("Finish the pending review or update before merging.")
                .foregroundStyle(Color.aw.railText)
        }
    }

    private func methodPicker(_ confirmation: PullRequestMergeConfirmation) -> some View {
        Picker(String(localized: "Merge method"), selection: $selectedMethod) {
            Text("Choose a method").tag(nil as PullRequestMergeMethod?)
            ForEach(confirmation.options) { option in
                Text(option.method.title).tag(Optional(option.method))
            }
        }
        .disabled(!matchesRevision || busy)
    }

    @ViewBuilder private var actions: some View {
        if pending && hasCurrentConnection && !unavailableConnection {
            Button(String(localized: "Check status")) { checkStatus() }.awButtonStyle(.ghost)
                .disabled(busy || presentations.blocksClose(for: target.identity))
        } else if hasCurrentConnection && currentTarget?.state == .open && (!matchesRevision || !inspectedRevision)
            && !unavailableConnection
        {
            Button(String(localized: "Review Published Changes"), action: onReviewChanges).awButtonStyle(.ghost, wraps: true)
        } else if let confirmation, outcome == nil, hasCurrentConnection, closedStatus == nil {
            Button(confirmation.kind == .queue ? String(localized: "Join queue") : confirmButtonTitle) {
                submit(confirmation)
            }
            .awButtonStyle(.primary, wraps: true)
            .disabled(
                busy || !matchesRevision || !writable || messageError != nil
                    || (confirmation.kind == .merge && selectedOption == nil))
        } else if closedStatus == nil && canRequestNewConfirmation {
            Button(String(localized: "Review merge status again")) {
                presentations.clearRetryableOutcome(for: target.identity)
                performPreparation()
            }
            .awButtonStyle(.ghost, wraps: true)
            .disabled(busy || !matchesRevision)
        }
        Button(String(localized: "Open on GitHub")) { openURL(target.identity.webURL) }
            .awButtonStyle(.link)
    }

    private var canRequestNewConfirmation: Bool {
        switch outcome {
        case .refused?, .leftQueue?: true
        case nil: confirmation == nil && (message != nil || unavailable != nil)
        default: false
        }
    }

    private var confirmButtonTitle: String {
        switch selectedMethod {
        case .squash: String(localized: "Confirm squash")
        case .merge: String(localized: "Confirm merge")
        case .rebase: String(localized: "Confirm rebase")
        case nil: String(localized: "Confirm merge")
        }
    }

    private func messageBinding(
        _ field: WritableKeyPath<PullRequestMergePresentations.CommitMessage, String>,
        initial: PullRequestMergePresentations.CommitMessage,
        option: PullRequestMergeOption
    ) -> Binding<String> {
        Binding {
            (presentations.commitDraft(for: target, method: option.method) ?? initial)[keyPath: field]
        } set: { text in
            var draft = presentations.commitDraft(for: target, method: option.method) ?? initial
            draft[keyPath: field] = text
            presentations.setCommitDraft(draft, for: target, method: option.method)
        }
    }
}

extension PullRequestMergeConfirmationView {

    private func performPreparation() {
        guard matchesRevision, inspectedRevision, closedStatus == nil else { return }
        unavailable = nil
        let generation = loadID
        run {
            let preparation = try await PullRequestMergeWriter.shared.prepare(target)
            guard generation == loadID else { return }
            switch preparation {
            case .confirm(let value):
                confirmation = value
                selectedMethod = value.preferredMethod ?? (value.options.count == 1 ? value.options.first?.method : nil)
            case .unavailable(let value):
                unavailable = value
            case .existing(let value):
                presentations.record(value, for: target.identity)
            }
        }
    }

    private func checkStatus() {
        guard let currentTarget, hasCurrentConnection else { return }
        run {
            let result = try await PullRequestMergeWriter.shared.reconcile(currentTarget)
            // Back dismisses this view. Only closing the last PR tab
            // discards the shared status that the read was checking.
            guard presentations.hasPending(for: target.identity) else { return }
            presentations.record(result, for: target.identity)
            onProviderUpdate()
        }
    }

    private func submit(_ confirmation: PullRequestMergeConfirmation) {
        guard matchesRevision, inspectedRevision, writable, messageError == nil, !busy else { return }
        let action: PullRequestMergeAction
        switch confirmation.kind {
        case .queue:
            action = .joinQueue
        case .merge:
            guard let selectedOption else { return }
            let message = selectedOption.acceptsCommitMessage ? customMessage : nil
            action = .merge(
                method: selectedOption.method, commitTitle: message?.title, commitMessage: message?.body
            )
        }
        run {
            self.confirmation = nil
            defer { statusFocused = true }
            _ = try await presentations.submit(confirmation, action: action)
            onProviderUpdate()
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        message = nil
        let start = loadID
        Task {
            defer { busy = false }
            do {
                try await action()
            } catch {
                if loadID == start { message = Self.message(for: error) }
            }
        }
    }

    private static func message(for error: Error) -> String {
        switch error {
        case let error as PullRequestWriteError:
            error.localizedDescription
        case ForgeError.accountMismatch, ForgeError.profileChanged, ForgeError.authenticationRequired:
            String(localized: "Verify the account in Source Control settings before continuing.")
        case ForgeError.paused(_, let until?):
            String(localized: "GitHub requests are paused until \(until.formatted()).")
        case ForgeError.offline, ForgeError.paused(.offline, _):
            String(localized: "Reconnect to GitHub before checking merge status.")
        case ForgeError.forbidden:
            String(localized: "This account does not have permission to check merge status.")
        default:
            String(localized: "The action could not be verified. Check the connection or open the pull request on GitHub.")
        }
    }

    @ViewBuilder
    private func providerObservations(_ observations: PullRequestMergeObservations) -> some View {
        let labels = Self.observationLabels(checks: observations.checks, review: observations.reviewDecision)
        if !labels.isEmpty {
            Text(labels).awFont(AwFont.UI.meta).foregroundStyle(Color.aw.railText)
        }
    }

    static func observationLabels(checks: String?, review: String?) -> String {
        let checksLabel: String? =
            switch checks {
            case "SUCCESS": String(localized: "Checks passed")
            case "FAILURE", "ERROR": String(localized: "Checks need attention")
            case "PENDING", "EXPECTED": String(localized: "Checks pending")
            default: nil
            }
        let reviewLabel: String? =
            switch review {
            case "APPROVED": String(localized: "Approved")
            case "CHANGES_REQUESTED": String(localized: "Changes requested")
            case "REVIEW_REQUIRED": String(localized: "Review required")
            default: nil
            }
        return [checksLabel, reviewLabel].compactMap { $0 }.joined(separator: " · ")
    }

    static func status(_ outcome: PullRequestMergeOutcome) -> String {
        switch outcome {
        case .merged: String(localized: "GitHub reports this pull request as merged.")
        case .queued(let entry):
            if let position = entry.position {
                String(localized: "In merge queue · Position \(position)")
            } else {
                String(localized: "In merge queue")
            }
        case .pending: String(localized: "Accepted by GitHub. Merge confirmation is pending.")
        case .refused: String(localized: "This merge request is no longer valid. Check the pull request for details.")
        case .uncertain:
            String(
                localized:
                    "GitHub has not confirmed the result. Check status or open the PR on GitHub. Another request for this commit is blocked in this session."
            )
        case .leftQueue: String(localized: "The pull request left the merge queue before merging.")
        }
    }

    private static func description(_ reason: PullRequestMergeUnavailable.Reason) -> String {
        switch reason {
        case .draft: String(localized: "Mark the draft ready for review on GitHub before merging.")
        case .closed: String(localized: "The pull request is closed.")
        case .providerBlocked: String(localized: "GitHub is blocking this merge. Additional repository rules may apply.")
        case .providerUndetermined: String(localized: "GitHub did not report merge eligibility. Check repository rules on GitHub.")
        case .permission: String(localized: "This account does not have permission to merge this pull request.")
        case .unsupported: String(localized: "This connection does not support merging in awesoMux. Open the pull request on GitHub.")
        }
    }
}
