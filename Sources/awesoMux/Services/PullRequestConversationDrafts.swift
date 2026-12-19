import AwesoMuxCore
import Foundation
import Observation

/// Shared only in this process. The document/session snapshot stores no draft payloads.
@MainActor
@Observable
final class PullRequestConversationDrafts {
    static let shared = PullRequestConversationDrafts()

    enum Kind: Hashable {
        case description
        case comment(quotedCommentID: String?)
        case reply(threadID: String)
        case resolution(threadID: String)
        case review
        case reviewLine(path: String, line: Int, side: String)
    }

    struct Key: Hashable {
        let pullRequest: PullRequestIdentity
        let revision: String?
        let kind: Kind
    }

    enum Phase {
        case editing
        case sending
        case conflict(latest: String)
        case failed(String)
        case uncertain(possibleMatch: URL?, target: PullRequestWriteCollisionKey)
    }

    struct Draft {
        var text: String
        var original: String
        var credentialGeneration: UUID
        var phase: Phase = .editing
    }

    private(set) var entries: [Key: Draft] = [:]
    private(set) var acknowledgementErrors: [Key: String] = [:]

    subscript(key: Key) -> Draft? { entries[key] }

    func open(_ key: Key, original: String = "", text: String = "", credentialGeneration: UUID) {
        guard entries[key] == nil else { return }
        entries[key] = Draft(text: text, original: original, credentialGeneration: credentialGeneration)
    }

    func setText(_ text: String, for key: Key) {
        guard let entry = entries[key] else { return }
        if case .sending = entry.phase { return }
        entries[key]?.text = text
    }

    func acceptLatest(_ latest: String, for key: Key) {
        guard case .conflict? = entries[key]?.phase else { return }
        entries[key]?.original = latest
        entries[key]?.phase = .editing
    }

    func confirmCredential(_ generation: UUID, for key: Key) {
        guard let draft = entries[key], canSend(draft.phase) else { return }
        entries[key]?.credentialGeneration = generation
    }

    func beginSubmission(_ key: Key, generation: UUID) -> Draft? {
        guard let draft = entries[key], draft.credentialGeneration == generation,
            canSend(draft.phase), !hasInFlightWrites(for: key.pullRequest),
            uncertainKey(for: key.pullRequest) == nil
        else { return nil }
        entries[key]?.phase = .sending
        return draft
    }

    func finishSubmission(_ key: Key, phase: Phase?) {
        guard case .sending? = entries[key]?.phase else { return }
        if let phase {
            entries[key]?.phase = phase
        } else {
            entries[key] = nil
        }
    }

    func uncertainKey(for pullRequest: PullRequestIdentity, providerID: String? = nil) -> Key? {
        let collision = providerID.map { PullRequestWriteCollisionKey(pullRequest, pullRequestID: $0) }
        return entries.first { key, draft in
            guard case .uncertain(_, let target) = draft.phase else { return false }
            return collision.map { $0 == target } ?? (key.pullRequest == pullRequest)
        }?.key
    }

    func recordAcknowledgementError(_ message: String?, for key: Key) {
        guard case .uncertain? = entries[key]?.phase else { return }
        acknowledgementErrors[key] = message
    }

    func acknowledgeUncertain(_ key: Key, applied: Bool) {
        guard case .uncertain? = entries[key]?.phase else { return }
        acknowledgementErrors[key] = nil
        if applied {
            entries[key] = nil
        } else {
            entries[key]?.phase = .editing
        }
    }

    func canSend(_ phase: Phase) -> Bool {
        switch phase {
        case .editing, .failed: true
        case .sending, .conflict, .uncertain: false
        }
    }

    func hasDirtyDrafts(for pullRequest: PullRequestIdentity? = nil) -> Bool {
        entries.contains { key, draft in
            (pullRequest == nil || key.pullRequest == pullRequest) && draft.text != draft.original
        }
    }

    func hasInFlightWrites(for pullRequest: PullRequestIdentity? = nil) -> Bool {
        entries.contains { key, draft in
            guard pullRequest == nil || key.pullRequest == pullRequest else { return false }
            if case .sending = draft.phase { return true }
            return false
        }
    }

    @discardableResult
    func discard(_ key: Key) -> Bool {
        if case .sending? = entries[key]?.phase { return false }
        if case .uncertain? = entries[key]?.phase { return false }
        entries[key] = nil
        return true
    }

    /// Call only after the user confirms a close or quit that discards drafts.
    @discardableResult
    func discardDrafts(for pullRequest: PullRequestIdentity? = nil) -> Bool {
        guard !hasInFlightWrites(for: pullRequest) else { return false }
        for key in Array(entries.keys) where pullRequest == nil || key.pullRequest == pullRequest {
            if case .uncertain? = entries[key]?.phase {
                // Keep the acknowledged-action affordance after discarding its private text.
                entries[key]?.text = ""
                entries[key]?.original = ""
            } else {
                entries[key] = nil
            }
        }
        return true
    }
}

@MainActor
struct PullRequestConversationContext {
    let pullRequest: PullRequestIdentity
    let feed: PullRequestFeed

    var drafts: PullRequestConversationDrafts { .shared }

    var uncertainKey: PullRequestConversationDrafts.Key? {
        drafts.uncertainKey(for: pullRequest, providerID: feed.summary?.id)
    }

    var credentialGeneration: UUID? {
        guard feed.problem == nil, feed.repository.profile.id == pullRequest.profileID,
            feed.repository.profile.host == pullRequest.host,
            feed.repository.profile.expectedAccount?.id == pullRequest.accountID,
            feed.repository.slug.lowercased() == pullRequest.repository, feed.number == pullRequest.number
        else { return nil }
        return feed.verifiedCredentialGeneration
    }

    func key(_ kind: PullRequestConversationDrafts.Kind, revision: String? = nil) -> PullRequestConversationDrafts.Key {
        .init(pullRequest: pullRequest, revision: revision, kind: kind)
    }

    func open(_ key: PullRequestConversationDrafts.Key, original: String = "", text: String = "") {
        guard let credentialGeneration else { return }
        drafts.open(key, original: original, text: text, credentialGeneration: credentialGeneration)
    }

    func submit(
        _ key: PullRequestConversationDrafts.Key,
        action: (PullRequestConversationDrafts.Draft) -> PullRequestConversationAction
    ) {
        guard let summary = feed.summary, let credentialGeneration, uncertainKey == nil,
            let draft = drafts.beginSubmission(key, generation: credentialGeneration)
        else { return }
        let target = PullRequestWriteCollisionKey(pullRequest, pullRequestID: summary.id)
        let intent = action(draft)
        Task {
            do {
                let writer = PullRequestConversationWriter.shared
                let prepared = try await writer.prepare(
                    identity: pullRequest, summary: summary,
                    credentialGeneration: credentialGeneration, action: intent
                )
                switch try await writer.submit(prepared) {
                case .applied(let update):
                    drafts.finishSubmission(key, phase: nil)
                    feed.applyConversationUpdate(
                        update, identity: pullRequest, credentialGeneration: credentialGeneration,
                        pullRequestID: summary.id, repositoryID: summary.repositoryID
                    )
                case .bodyConflict(let current, _):
                    drafts.finishSubmission(key, phase: .conflict(latest: current))
                case .possibleMatch(let url):
                    drafts.finishSubmission(key, phase: .uncertain(possibleMatch: url, target: target))
                case .unconfirmed:
                    drafts.finishSubmission(key, phase: .uncertain(possibleMatch: nil, target: target))
                }
            } catch {
                drafts.finishSubmission(key, phase: .failed(Self.message(for: error)))
            }
        }
    }

    func acknowledgeUncertain(_ key: PullRequestConversationDrafts.Key, applied: Bool) {
        guard let summary = feed.summary, let credentialGeneration, uncertainKey == key else {
            drafts.recordAcknowledgementError(Self.message(for: PullRequestWriteError.verificationFailed), for: key)
            return
        }
        drafts.recordAcknowledgementError(nil, for: key)
        Task {
            do {
                try await PullRequestConversationWriter.shared.acknowledgeUncertainResult(
                    for: pullRequest, summary: summary, credentialGeneration: credentialGeneration
                )
                drafts.acknowledgeUncertain(key, applied: applied)
                if applied { feed.refresh() }
            } catch {
                drafts.recordAcknowledgementError(Self.message(for: error), for: key)
            }
        }
    }

    static func message(for error: Error) -> String {
        switch error {
        case ForgeError.accountMismatch, ForgeError.profileChanged, ForgeError.authenticationRequired:
            String(localized: "Recheck the posting account in Source Control settings.")
        case ForgeError.forbidden:
            String(localized: "The posting account lacks permission for this action.")
        case ForgeError.paused(_, let until?):
            String(localized: "Try again after \(until.formatted(.dateTime.hour().minute())).")
        case ForgeError.offline, ForgeError.paused(.offline, _):
            String(localized: "Reconnect to GitHub and try again.")
        default:
            (error as? LocalizedError)?.errorDescription ?? String(localized: "GitHub could not complete the action.")
        }
    }
}
