import AwesoMuxCore
import DesignSystem
import Observation
import SwiftUI

@MainActor
@Observable
final class PullRequestReviewDraftStore {
    static let shared = PullRequestReviewDraftStore()

    struct Key: Hashable {
        let identity: PullRequestIdentity
        let providerID: String
        let repositoryID: String
        let generation: UUID
        let base: String
        let head: String

        init(_ target: PullRequestWriteTarget) {
            identity = target.identity
            providerID = target.pullRequestID
            repositoryID = target.repositoryID
            generation = target.credentialGeneration
            base = target.baseOID.lowercased()
            head = target.headOID.lowercased()
        }

        func matchesVerifiedIdentity(_ other: Self) -> Bool {
            identity == other.identity && providerID == other.providerID && repositoryID == other.repositoryID
        }

        func conflictsWithSubmission(_ other: Self) -> Bool {
            PullRequestWriteCollisionKey(identity, pullRequestID: providerID)
                == PullRequestWriteCollisionKey(other.identity, pullRequestID: other.providerID)
        }
    }

    struct Line: Identifiable {
        let id = UUID()
        let location: UnifiedPatch.Location
        var body = ""
    }

    struct Draft {
        var verdict: PullRequestReviewVerdict = .comment
        var body = ""
        var lines: [Line] = []
        var confirmation: PullRequestReviewConfirmation?
        var message: String?
        var isUncertain = false
        var isSubmitting = false

        var hasContent: Bool {
            !body.isEmpty || !lines.isEmpty || confirmation != nil || (verdict != .comment && !isUncertain)
        }
    }

    private var drafts: [Key: Draft] = [:]
    private var targets: [Key: PullRequestWriteTarget] = [:]

    func register(_ target: PullRequestWriteTarget) {
        targets[Key(target)] = target
    }

    func earlierDrafts(than target: PullRequestWriteTarget) -> [PullRequestWriteTarget] {
        let current = Key(target)
        return targets.filter { key, _ in
            key != current && key.matchesVerifiedIdentity(current)
                && drafts[key].map { $0.hasContent || $0.isUncertain || $0.isSubmitting } == true
        }
        .sorted { left, right in
            let leftUncertain = drafts[left.key]?.isUncertain == true
            let rightUncertain = drafts[right.key]?.isUncertain == true
            if leftUncertain != rightUncertain { return leftUncertain }
            if left.key.head != right.key.head { return left.key.head < right.key.head }
            if left.key.base != right.key.base { return left.key.base < right.key.base }
            return left.key.generation.uuidString < right.key.generation.uuidString
        }
        .map(\.value)
    }

    func hasBlockedReviewOnAnotherProfile(for key: Key) -> Bool {
        drafts.contains { other, draft in
            other.identity.profileID != key.identity.profileID
                && other.conflictsWithSubmission(key) && (draft.isSubmitting || draft.isUncertain)
        }
    }

    subscript(key: Key) -> Draft {
        get { drafts[key] ?? Draft() }
        set { drafts[key] = newValue }
    }

    func markStale(_ key: Key) {
        drafts[key]?.confirmation = nil
    }

    func discard(_ key: Key) {
        guard drafts[key]?.isSubmitting != true, drafts[key]?.isUncertain != true else { return }
        drafts.removeValue(forKey: key)
        targets.removeValue(forKey: key)
    }

    func hasPending(for identity: PullRequestIdentity) -> Bool {
        hasDirtyDrafts(for: identity) || hasInFlightWrites(for: identity) || hasUncertainWrites(for: identity)
    }

    func hasDirtyDrafts(for identity: PullRequestIdentity? = nil) -> Bool {
        drafts.contains { (identity == nil || $0.key.identity == identity) && $0.value.hasContent }
    }

    func hasInFlightWrites(for identity: PullRequestIdentity? = nil) -> Bool {
        drafts.contains { (identity == nil || $0.key.identity == identity) && $0.value.isSubmitting }
    }

    func hasUncertainWrites(for identity: PullRequestIdentity? = nil) -> Bool {
        drafts.contains { (identity == nil || $0.key.identity == identity) && $0.value.isUncertain }
    }

    func blocksSubmission(for key: Key) -> Bool {
        drafts.contains { other, draft in
            other.conflictsWithSubmission(key) && (draft.isSubmitting || draft.isUncertain)
        }
    }

    func discardDrafts(for identity: PullRequestIdentity) {
        guard !hasInFlightWrites(for: identity) else { return }
        for key in Array(drafts.keys) where key.identity == identity {
            if let draft = drafts[key], draft.isUncertain {
                drafts[key] = Draft(
                    verdict: draft.verdict,
                    message: String(localized: "The previous review needs verification on GitHub."),
                    isUncertain: true
                )
            } else {
                discard(key)
            }
        }
    }
}

struct PullRequestReviewComposer: View {
    let target: PullRequestWriteTarget
    let snapshot: PublishedChangesSnapshot?
    let isCurrent: Bool
    let isAuthor: Bool
    let onSuccess: () -> Void
    let onClose: () -> Void
    var reconciliationTarget: PullRequestWriteTarget? = nil

    @State private var store = PullRequestReviewDraftStore.shared
    @State private var confirmDiscard = false

    private var key: PullRequestReviewDraftStore.Key { .init(target) }
    private var draft: PullRequestReviewDraftStore.Draft { store[key] }
    private var isEditing: Bool {
        isCurrent && !store.blocksSubmission(for: key) && draft.confirmation == nil
    }

    private var visibleConfirmation: PullRequestReviewConfirmation? {
        isCurrent ? draft.confirmation : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            heading
                .padding(.horizontal, AwSpacing.panelPadding)
                .padding(.top, 8)
                .layoutPriority(1)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if !isCurrent {
                        staleDraftDetails
                    }

                    if let visibleConfirmation {
                        confirmationView(visibleConfirmation)
                    } else if isCurrent, !draft.isUncertain {
                        editor
                    } else {
                        readOnlyDraft
                    }

                    if let message = draft.message {
                        Text(message).foregroundStyle(Color.aw.railText)
                    } else if draft.isUncertain, reconciliationTarget == nil {
                        Text("Refresh this pull request to verify the connection before checking review status.")
                            .foregroundStyle(Color.aw.railText)
                    } else if store.hasBlockedReviewOnAnotherProfile(for: key) {
                        Text("Open this pull request with the source control profile used for the earlier review to check its status.")
                            .foregroundStyle(Color.aw.railText)
                    } else if !draft.isSubmitting, !draft.isUncertain, store.blocksSubmission(for: key) {
                        Text("A previous submission needs to finish or be checked before you can send another review.")
                            .foregroundStyle(Color.aw.railText)
                    }
                }
                .padding(.horizontal, AwSpacing.panelPadding)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            actionFooter
                .padding(.horizontal, AwSpacing.panelPadding)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: AwSpacing.footerChrome)
                .layoutPriority(1)
        }
        .frame(maxHeight: 330)
        .awFont(AwFont.UI.label)
        .background(Color.aw.surface.chrome)
        .confirmationDialog("Discard the pending review draft?", isPresented: $confirmDiscard) {
            Button("Discard Draft", role: .destructive) {
                store.discard(key); onClose()
            }
        }
        .onChange(of: isCurrent, initial: true) {
            if !isCurrent { store.markStale(key) }
        }
    }

    private var staleDraftDetails: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let reconciliationTarget, reconciliationTarget.credentialGeneration != target.credentialGeneration {
                Text("This draft belongs to an earlier source control connection.")
            } else {
                Text("This draft is attached to its original published revision.")
            }
            Text("Head \(key.head)")
                .awFont(AwFont.Mono.meta)
                .textSelection(.enabled)
            Text("Base \(key.base)")
                .awFont(AwFont.Mono.meta)
                .textSelection(.enabled)
        }
        .foregroundStyle(Color.aw.railText)
    }

    private var heading: some View {
        HStack {
            Text("Review").awFont(AwFont.UI.sectionHead)
            Spacer()
            Button("Close Review", systemImage: "xmark") {
                store.markStale(key)
                if !draft.hasContent, !draft.isUncertain, !draft.isSubmitting { store.discard(key) }
                onClose()
            }
            .labelStyle(.iconOnly)
            .awButtonStyle(.link)
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Verdict", selection: binding(\.verdict)) {
                Text("Comment").tag(PullRequestReviewVerdict.comment)
                if !isAuthor {
                    Text("Approve").tag(PullRequestReviewVerdict.approve)
                    Text("Request changes").tag(PullRequestReviewVerdict.requestChanges)
                }
            }
            .disabled(!isEditing)
            TextEditor(text: binding(\.body))
                .awFont(AwFont.UI.body)
                .frame(minHeight: 44, idealHeight: 60, maxHeight: 90)
                .accessibilityLabel("Review summary")
                .disabled(!isEditing)
            ForEach(draft.lines) { line in
                HStack(alignment: .top) {
                    lineLabel(line.location)
                        .awFont(AwFont.Mono.meta)
                        .lineLimit(1)
                    Spacer()
                    Button("Remove Line Draft", systemImage: "minus.circle") {
                        store[key].lines.removeAll { $0.id == line.id }
                    }
                    .labelStyle(.iconOnly)
                    .disabled(!isEditing)
                }
                TextEditor(
                    text: Binding(
                        get: { store[key].lines.first(where: { $0.id == line.id })?.body ?? "" },
                        set: { text in
                            guard let index = store[key].lines.firstIndex(where: { $0.id == line.id }) else { return }
                            store[key].lines[index].body = text
                        }
                    )
                )
                .awFont(AwFont.UI.body)
                .frame(minHeight: 36, maxHeight: 60)
                .accessibilityLabel("Line review comment")
                .disabled(!isEditing)
            }
        }
    }

    private func lineLabel(_ location: UnifiedPatch.Location) -> Text {
        let side = location.side == .old ? String(localized: "Old line") : String(localized: "New line")
        return Text("\(location.path) · \(side) \(String(location.line))")
    }

    private var readOnlyDraft: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verdictLabel(draft.verdict)).awFont(AwFont.UI.sectionHead)
            if !draft.body.isEmpty { Text(draft.body).textSelection(.enabled) }
            ForEach(draft.lines) { line in
                lineLabel(line.location).awFont(AwFont.Mono.meta)
                Text(line.body).textSelection(.enabled)
            }
        }
    }

    private var actionFooter: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                secondaryAction.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                primaryAction.fixedSize(horizontal: true, vertical: false)
            }

            VStack(alignment: .trailing, spacing: 6) {
                secondaryAction
                primaryAction
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    @ViewBuilder
    private var secondaryAction: some View {
        if visibleConfirmation != nil {
            Button("Back") { store[key].confirmation = nil }.disabled(draft.isSubmitting)
        } else if draft.hasContent {
            Button("Discard Draft", role: .destructive) { confirmDiscard = true }
                .disabled(draft.isSubmitting || draft.isUncertain)
        }
    }

    @ViewBuilder
    private var primaryAction: some View {
        if let visibleConfirmation {
            Button("Submit Review") { submit(visibleConfirmation) }
                .awButtonStyle(.primary)
                .disabled(!isCurrent || store.blocksSubmission(for: key))
        } else if draft.isUncertain {
            Button("Check Status") { reconcile() }
                .disabled(draft.isSubmitting || reconciliationTarget == nil)
        } else {
            Button("Review Submission") { prepareConfirmation() }
                .awButtonStyle(.primary)
                .disabled(!isEditing)
        }
    }

    private func confirmationView(_ confirmation: PullRequestReviewConfirmation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verdictLabel(confirmation.verdict)).awFont(AwFont.UI.sectionHead)
            Text("\(target.profile.name) · @\(target.identity.accountLogin) · \(target.identity.host)")
            Text("\(target.identity.repository) #\(target.identity.number)")
            Text("Commit \(confirmation.revision.head)").awFont(AwFont.Mono.meta)
                .textSelection(.enabled)
            if !confirmation.body.isEmpty { Text(confirmation.body).textSelection(.enabled) }
            ForEach(confirmation.lineDrafts) { line in
                lineLabel(line.location).awFont(AwFont.Mono.meta)
                Text(line.body).textSelection(.enabled)
            }
        }
    }

    private func binding<Value>(_ field: WritableKeyPath<PullRequestReviewDraftStore.Draft, Value>) -> Binding<Value> {
        Binding(get: { store[key][keyPath: field] }, set: { store[key][keyPath: field] = $0 })
    }

    private func prepareConfirmation() {
        guard isEditing, let revision = PublishedChangesRevision(base: key.base, head: key.head) else { return }
        do {
            let pending = draft.lines.map {
                PullRequestReviewLineDraft(id: $0.id, location: $0.location, body: $0.body)
            }
            store[key].confirmation = try PullRequestReviewConfirmation(
                target: target, reviewedRevision: revision, snapshot: snapshot,
                verdict: isAuthor ? .comment : draft.verdict, body: draft.body, lineDrafts: pending
            )
            store[key].message = nil
        } catch {
            store[key].message = PullRequestConversationContext.message(for: error)
        }
    }

    private func submit(_ confirmation: PullRequestReviewConfirmation) {
        guard isCurrent, draft.confirmation?.id == confirmation.id, !store.blocksSubmission(for: key) else { return }
        store[key].isSubmitting = true
        Task {
            do {
                _ = try await PullRequestVerdictWriter.shared.submit(confirmation)
                finish()
            } catch {
                store[key].confirmation = nil
                store[key].isSubmitting = false
                if case PullRequestReviewSubmissionError.outcomeUnknown = error { store[key].isUncertain = true }
                store[key].message = PullRequestConversationContext.message(for: error)
            }
        }
    }

    private func reconcile() {
        guard draft.isUncertain, !draft.isSubmitting, let reconciliationTarget,
            key.matchesVerifiedIdentity(.init(reconciliationTarget))
        else { return }
        store[key].isSubmitting = true
        Task {
            do {
                if try await PullRequestVerdictWriter.shared.reconcile(target: reconciliationTarget) != nil {
                    finish()
                } else {
                    store[key].isSubmitting = false
                    store[key].message = String(localized: "Check the pull request on GitHub to verify whether the review was submitted.")
                }
            } catch {
                store[key].isSubmitting = false
                store[key].message = PullRequestConversationContext.message(for: error)
            }
        }
    }

    private func finish() {
        store[key].isSubmitting = false
        store[key].isUncertain = false
        store.discard(key)
        onSuccess()
        onClose()
    }

    private func verdictLabel(_ verdict: PullRequestReviewVerdict) -> String {
        switch verdict {
        case .comment: String(localized: "Comment")
        case .approve: String(localized: "Approve")
        case .requestChanges: String(localized: "Request changes")
        }
    }
}
