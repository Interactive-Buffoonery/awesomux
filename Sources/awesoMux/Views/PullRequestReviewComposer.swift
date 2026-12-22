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
    let title: String?
    let snapshot: PublishedChangesSnapshot?
    let isCurrent: Bool
    let isAuthor: Bool
    let onSuccess: () -> Void
    let onClose: () -> Void
    var reconciliationTarget: PullRequestWriteTarget? = nil
    var initialLine: UUID? = nil

    @State private var store = PullRequestReviewDraftStore.shared
    @State private var confirmDiscard = false
    @Environment(\.awAccent) private var accent
    @State private var contentHeight: CGFloat = 180

    private var key: PullRequestReviewDraftStore.Key { .init(target) }
    private var draft: PullRequestReviewDraftStore.Draft { store[key] }
    private var isEditing: Bool {
        isCurrent && !store.blocksSubmission(for: key) && draft.confirmation == nil
    }

    private var visibleConfirmation: PullRequestReviewConfirmation? {
        isCurrent ? draft.confirmation : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                if visibleConfirmation != nil {
                    Text("Submit review for PR #\(String(target.identity.number))?").dialogTitle()
                } else {
                    Text("Review PR #\(String(target.identity.number))").dialogTitle()
                }
                if let title {
                    Text(title).foregroundStyle(Color.aw.railText).lineLimit(3).help(title)
                }
            }
            ScrollViewReader { proxy in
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
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(3)
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.height
                    } action: {
                        contentHeight = $0
                    }
                }
                .frame(height: min(contentHeight, 340))
                .scrollBounceBehavior(.basedOnSize)
                .id(visibleConfirmation?.id)
                .task {
                    if visibleConfirmation == nil, let initialLine {
                        proxy.scrollTo(initialLine, anchor: .center)
                    }
                }
            }
            actionFooter
        }
        .dialogSurface()
        .interactiveDismissDisabled(draft.isSubmitting)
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

    private var editor: some View {
        VStack(alignment: .leading, spacing: 10) {
            AgentActionFlowLayout(spacing: 6) {
                ForEach(PullRequestReviewVerdict.allCases, id: \.self) { verdict in
                    if verdict == .comment || !isAuthor {
                        let selected = verdict == draft.verdict || isAuthor
                        Button(verdictLabel(verdict)) { store[key].verdict = verdict }
                            .awButtonStyle(selected ? .primary : .link)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Verdict")
            .disabled(!isEditing)
            PullRequestDraftEditor(
                text: binding(\.body), placeholder: String(localized: "Write a review…"), initiallyFocused: initialLine == nil
            )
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
                PullRequestDraftEditor(
                    text: Binding(
                        get: { store[key].lines.first(where: { $0.id == line.id })?.body ?? "" },
                        set: { text in
                            guard let index = store[key].lines.firstIndex(where: { $0.id == line.id }) else { return }
                            store[key].lines[index].body = text
                        }
                    ), minimumHeight: 60, initiallyFocused: initialLine == line.id
                )
                .id(line.id)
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

    @ViewBuilder
    private var actionFooter: some View {
        if let confirmation = visibleConfirmation {
            AwDecisionFooter(
                action: String(localized: "Submit Review"),
                hint: String(localized: "Press ⌘Return to submit. Return or Esc cancels."),
                disabled: !isCurrent || store.blocksSubmission(for: key), destructive: false,
                cancel: { if !draft.isSubmitting { store[key].confirmation = nil } },
                accept: { submit(confirmation) })
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    discardButton
                    Spacer(minLength: 0)
                    editActions
                }
                VStack(alignment: .trailing, spacing: 8) {
                    discardButton
                    editActions
                }.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    @ViewBuilder
    private var discardButton: some View {
        if draft.hasContent && !draft.isUncertain {
            Button("Discard Draft", role: .destructive) { confirmDiscard = true }
                .awButtonStyle(.link)
                .disabled(draft.isSubmitting)
        }
    }

    @ViewBuilder
    private var editActions: some View {
        Button("Close", action: onClose)
            .awButtonStyle(.ghost)
            .keyboardShortcut(.cancelAction)
            .disabled(draft.isSubmitting)
        if draft.isUncertain {
            Button("Check Status") { reconcile() }
                .awButtonStyle(.primary)
                .disabled(draft.isSubmitting || reconciliationTarget == nil)
        } else if isCurrent {
            Button("Preview review") { prepareConfirmation() }
                .awButtonStyle(.primary)
                .disabled(!isEditing || !hasReviewContent)
        }
    }

    private var hasReviewContent: Bool {
        guard draft.lines.allSatisfy({ !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return false }
        let verdict: PullRequestReviewVerdict = isAuthor ? .comment : draft.verdict
        return verdict == .approve || !draft.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (verdict == .comment && !draft.lines.isEmpty)
    }

    private func confirmationView(_ confirmation: PullRequestReviewConfirmation) -> some View {
        let identity = target.identity
        let head = confirmation.revision.head
        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verdictLabel(confirmation.verdict))
                    .awFont(AwFont.UI.title)
                    .foregroundStyle(Color.aw.accentOnChrome(accent.accent))
                    .accessibilityAddTraits(.isHeader)
                if !confirmation.body.isEmpty {
                    Text(confirmation.body).textSelection(.enabled)
                }
                ForEach(confirmation.lineDrafts) { line in
                    Divider()
                    lineLabel(line.location)
                        .awFont(AwFont.Mono.meta)
                        .foregroundStyle(Color.aw.railText)
                    Text(line.body).textSelection(.enabled)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color.aw.surface.window, in: RoundedRectangle(cornerRadius: AwRadius.button))
            .overlay {
                RoundedRectangle(cornerRadius: AwRadius.button)
                    .strokeBorder(Color.aw.border2)
                    .allowsHitTesting(false)
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                GridRow(alignment: .firstTextBaseline) {
                    Text("Posting as").foregroundStyle(Color.aw.railText)
                    Text("@\(identity.accountLogin) · \(target.profile.name)")
                }
                GridRow(alignment: .firstTextBaseline) {
                    Text("Repository").foregroundStyle(Color.aw.railText)
                    Text("\(identity.host)/\(identity.repository)")
                }
                GridRow(alignment: .firstTextBaseline) {
                    Text("Commit").foregroundStyle(Color.aw.railText)
                    Text(String(head.prefix(8)))
                        .awFont(AwFont.Mono.meta)
                        .help(head)
                        .accessibilityLabel(head)
                        .contextMenu {
                            Button("Copy Full Commit SHA") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(head, forType: .string)
                            }
                        }
                }
            }
            .awFont(AwFont.UI.label)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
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
