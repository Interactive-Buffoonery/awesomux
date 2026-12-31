import AwesoMuxCore
import DesignSystem
import SwiftUI

extension PullRequestMergeConfirmationView {

    @ViewBuilder
    func confirmationFields(_ confirmation: PullRequestMergeConfirmation) -> some View {
        Text(confirmation.title)
            .awFont(AwFont.Interface.label)
        providerObservations(confirmation.observations)
        Text("\(confirmation.headRef) → \(confirmation.baseRef)")
            .awFont(AwFont.Mono.meta)
            .foregroundStyle(Color.awesoMux.railText)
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
            .foregroundStyle(Color.awesoMux.railText)
            .textSelection(.enabled)
        if confirmation.kind == .queue {
            Text("Queue \(repository) #\(number) at \(head) into \(base) on \(host) as \(login) (\(profile)).")
            if let method = confirmation.queueMethod {
                Text(method.title).foregroundStyle(Color.awesoMux.railText)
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
            commitMessageFields
        }
        if !matchesRevision && inspectedRevision {
            Text("The branch changed. Review the new push before continuing.")
                .foregroundStyle(Color.awesoMux.railText)
        }
        if !writable {
            Text("Finish the pending review or update before merging.")
                .foregroundStyle(Color.awesoMux.railText)
        }
    }

    @ViewBuilder
    private var commitMessageFields: some View {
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
                Text("Commit message").awFont(AwFont.Interface.meta)
                TextEditor(text: messageBinding(\.body, initial: message, option: option))
                    .frame(minHeight: 70)
                    .accessibilityLabel("Commit message")
                    .disabled(busy)
                if let messageError {
                    Text(messageError)
                        .awFont(AwFont.Interface.meta)
                        .foregroundStyle(Color.awesoMux.status.needs)
                }
            } else {
                Text("GitHub will use the repository’s default commit message.")
            }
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

    @ViewBuilder var actions: some View {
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

    func performPreparation() {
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

    func submit(_ confirmation: PullRequestMergeConfirmation) {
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

    static func message(for error: Error) -> String {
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
    func providerObservations(_ observations: PullRequestMergeObservations) -> some View {
        let labels = Self.observationLabels(checks: observations.checks, review: observations.reviewDecision)
        if !labels.isEmpty {
            Text(labels).awFont(AwFont.Interface.meta).foregroundStyle(Color.awesoMux.railText)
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

    static func description(_ reason: PullRequestMergeUnavailable.Reason) -> String {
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
