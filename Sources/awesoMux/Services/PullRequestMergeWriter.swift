import AwesoMuxCore
import Foundation

actor PullRequestMergeWriter {
    static let shared = PullRequestMergeWriter()

    private struct Prepared {
        let confirmation: PullRequestMergeConfirmation
        let decisions: [PullRequestMergeProvider.Snapshot.Reviews.Node]
        let repository: PullRequestMergeProvider.Repository
        let queue: PullRequestMergeProvider.Snapshot.Queue?
        let expiresAt: ContinuousClock.Instant
    }

    private struct Outstanding {
        enum State {
            case accepted
            case queued(PullRequestQueuePosition?)
            case ambiguous
        }

        let target: PullRequestWriteTarget
        let baseRef: String
        var state: State

        func matches(_ current: PullRequestWriteTarget) -> Bool {
            matchesRecoveryTarget(current)
                && target.profile == current.profile && target.credentialGeneration == current.credentialGeneration
        }

        func matchesRecoveryTarget(_ current: PullRequestWriteTarget) -> Bool {
            target.identity == current.identity
                && target.repositoryID == current.repositoryID
                && target.pullRequestID == current.pullRequestID
                && target.profile.apiBaseURL == current.profile.apiBaseURL
                && target.profile.graphQLURL == current.profile.graphQLURL
        }
    }

    private var confirmations: [PullRequestWriteCollisionKey: Prepared] = [:]
    private var working: Set<PullRequestWriteCollisionKey> = []
    private var outstanding: [PullRequestWriteCollisionKey: Outstanding] = [:]

    func prepare(_ target: PullRequestWriteTarget) async throws -> PullRequestMergePreparation {
        try await target.verifyCurrentCredential()
        let key = target.collisionKey
        try begin(key)
        defer { working.remove(key) }
        let now = ContinuousClock.now
        confirmations = confirmations.filter { $0.value.expiresAt > now }
        if let progress = outstanding[key] {
            guard progress.matchesRecoveryTarget(target) else { throw PullRequestWriteError.unresolvedPreviousWrite }
            guard progress.matches(target) else { return .existing(.uncertain) }
            switch progress.state {
            case .accepted: return .existing(.pending)
            case .queued(let position): return .existing(position.map(PullRequestMergeOutcome.queued) ?? .pending)
            case .ambiguous: return .existing(.uncertain)
            }
        }

        let snapshot: PullRequestMergeProvider.Snapshot
        do {
            snapshot = try await read(target, purpose: "open")
        } catch PullRequestWriteError.unsupported {
            return .unavailable(PullRequestMergeUnavailable(reason: .unsupported, observations: nil))
        }
        if let outcome = observeConfirmedState(snapshot, target: target, baseRef: nil) {
            return .existing(outcome)
        }
        try target.verifyPullRequest(snapshot.target, requireRevision: true)
        if let reason = unavailability(snapshot) {
            return .unavailable(PullRequestMergeUnavailable(reason: reason, observations: snapshot.observations))
        }
        guard let decisions = snapshot.completeReviewDecisions else {
            return .unavailable(PullRequestMergeUnavailable(reason: .providerUndetermined, observations: snapshot.observations))
        }
        let options = snapshot.isMergeQueueEnabled ? [] : snapshot.allowedOptions
        let preferred = options.first { $0.method.rawValue == snapshot.repository.viewerDefaultMergeMethod }?.method
        let confirmation = PullRequestMergeConfirmation(
            id: UUID(), target: target, kind: snapshot.isMergeQueueEnabled ? .queue : .merge,
            title: snapshot.title, headRef: snapshot.headRefName, baseRef: snapshot.baseRefName,
            observations: snapshot.observations, options: options, preferredMethod: preferred,
            queueMethod: snapshot.mergeQueue?.configuration?.mergeMethod.flatMap(PullRequestMergeMethod.init(rawValue:))
        )
        confirmations[key] = Prepared(
            confirmation: confirmation, decisions: decisions, repository: snapshot.repository,
            queue: snapshot.mergeQueue, expiresAt: .now + .seconds(120)
        )
        return .confirm(confirmation)
    }

    func submit(_ confirmation: PullRequestMergeConfirmation, action: PullRequestMergeAction) async throws
        -> PullRequestMergeOutcome
    {
        let key = confirmation.target.collisionKey
        try begin(key)
        defer { working.remove(key) }
        guard outstanding[key] == nil else { throw PullRequestWriteError.unresolvedPreviousWrite }
        guard let saved = confirmations[key],
            saved.confirmation.id == confirmation.id, saved.expiresAt > .now
        else { throw PullRequestWriteError.expiredConfirmation }

        confirmations.removeValue(forKey: key)

        // Use the actor's copy so callers cannot substitute a target or options
        // while presenting the nonce from a real confirmation.
        let accepted = saved.confirmation
        let target = accepted.target
        let request = try mutation(accepted, action: action)
        try await target.verifyCurrentCredential()
        let before = try await read(target, purpose: "submit")
        if let outcome = observeConfirmedState(before, target: target, baseRef: accepted.baseRef) {
            return outcome
        }
        try target.verifyPullRequest(before.target, requireRevision: true)
        guard before.baseRefName == accepted.baseRef, before.headRefName == accepted.headRef,
            before.title == accepted.title, before.observations == accepted.observations,
            before.repository == saved.repository, before.completeReviewDecisions == saved.decisions,
            before.mergeQueue == saved.queue,
            before.isMergeQueueEnabled == (accepted.kind == .queue),
            before.isMergeQueueEnabled || before.allowedOptions == accepted.options
        else { throw PullRequestWriteError.revisionChanged }
        guard unavailability(before) == nil else { throw PullRequestWriteError.revisionChanged }
        guard saved.expiresAt > .now else { throw PullRequestWriteError.expiredConfirmation }

        try Task.checkCancellation()
        let outcome: PullRequestMergeOutcome
        do {
            let response = try await ForgeClient.shared.requestWithIdentity(
                target.profile, request: request, intent: .explicit,
                requiredCredentialGeneration: target.credentialGeneration
            )
            outcome = responseOutcome(response.data, confirmation: accepted)
        } catch ForgeMutationDispatchError.verificationFailed {
            throw PullRequestWriteError.verificationFailed
        } catch ForgeError.paused(_, let until) {
            throw PullRequestWriteError.paused(until: until)
        } catch ForgeError.forbidden {
            outcome = .refused
        } catch ForgeError.accountMismatch, ForgeError.profileChanged, ForgeError.authenticationRequired {
            throw PullRequestWriteError.connectionChanged
        } catch ForgeError.unsupported {
            throw PullRequestWriteError.unsupported
        } catch ForgeError.providerStatus(let status) where [400, 405, 409, 422].contains(status) {
            outcome = .refused
        } catch {
            // A dropped response, including cancellation after dispatch, cannot
            // authorize a replay. Preserve only the target identifiers.
            outstanding[key] = Outstanding(target: target, baseRef: accepted.baseRef, state: .ambiguous)
            let recovered = await recover(target, default: .uncertain)
            await invalidateReader(target)
            return recovered
        }
        switch outcome {
        case .pending:
            outstanding[key] = Outstanding(target: target, baseRef: accepted.baseRef, state: .accepted)
        case .queued(let position):
            outstanding[key] = Outstanding(target: target, baseRef: accepted.baseRef, state: .queued(position))
        case .uncertain:
            outstanding[key] = Outstanding(target: target, baseRef: accepted.baseRef, state: .ambiguous)
        default:
            break
        }
        let result: PullRequestMergeOutcome
        switch outcome {
        case .uncertain, .refused:
            // A definitive refusal can still coincide with another actor
            // merging the exact revision. Report the new authoritative state.
            if case .refused = outcome, let state = try? await read(target, purpose: "reconcile") {
                result = observeConfirmedState(state, target: target, baseRef: accepted.baseRef) ?? outcome
            } else {
                result = await recover(target, default: outcome)
            }
        default:
            result = outcome
        }
        await invalidateReader(target)
        return result
    }

    func reconcile(_ target: PullRequestWriteTarget) async throws -> PullRequestMergeOutcome {
        let key = target.collisionKey
        try begin(key)
        defer { working.remove(key) }
        try await target.verifyCurrentCredential()
        // A fresh, read-only status check can use a rotated credential for the
        // original provider target. The old confirmation remains unusable.
        if let progress = outstanding[key], !progress.matchesRecoveryTarget(target) {
            throw PullRequestWriteError.connectionChanged
        }
        let state = try await read(target, purpose: "reconcile")
        let outcome = reconcileState(state, target: target)
        await invalidateReader(target)
        return outcome
    }

    private func begin(_ key: PullRequestWriteCollisionKey) throws {
        guard working.insert(key).inserted else { throw PullRequestWriteError.alreadySubmitting }
    }

    private func read(_ target: PullRequestWriteTarget, purpose: String) async throws -> PullRequestMergeProvider.Snapshot {
        let variables = try JSONEncoder().encode(["id": target.pullRequestID])
        let document =
            target.profile.host == "github.com"
            ? PullRequestMergeProvider.githubSnapshotDocument : PullRequestMergeProvider.snapshotDocument
        let request = ForgeRequest.graphQL(
            document: document, variables: variables, resourceKey: target.resource + "/merge-" + purpose)
        let response = try await ForgeClient.shared.requestWithIdentity(
            target.profile, request: request, intent: .explicit,
            requiredCredentialGeneration: target.credentialGeneration, fresh: true
        )
        guard
            let envelope = try? JSONDecoder().decode(
                PullRequestMergeProvider.Envelope<PullRequestMergeProvider.Query>.self, from: response.data
            )
        else { throw PullRequestWriteError.verificationFailed }
        if let errors = envelope.errors, !errors.isEmpty {
            if errors.allSatisfy(\.unsupportedField) { throw PullRequestWriteError.unsupported }
            throw PullRequestWriteError.verificationFailed
        }
        guard let data = envelope.data else { throw PullRequestWriteError.verificationFailed }
        guard data.viewer.login.caseInsensitiveCompare(target.identity.accountLogin) == .orderedSame else {
            throw PullRequestWriteError.connectionChanged
        }
        guard let model = data.node else { throw PullRequestWriteError.targetChanged }
        try target.verifyPullRequest(model.target, requireRevision: false)
        return model
    }

    private func unavailability(_ snapshot: PullRequestMergeProvider.Snapshot) -> PullRequestMergeUnavailable.Reason? {
        guard snapshot.target.state == "OPEN", !snapshot.merged else { return .closed }
        guard !snapshot.isDraft else { return .draft }
        guard ["WRITE", "MAINTAIN", "ADMIN"].contains(snapshot.repository.viewerPermission ?? "") else {
            return .permission
        }
        // GitHub evaluates protection rules. A green rollup or an approval
        // count by itself cannot authorize the action, even for an admin.
        guard snapshot.mergeStateStatus != "UNKNOWN", snapshot.mergeable != "UNKNOWN",
            snapshot.isMergeQueueEnabled == (snapshot.mergeQueue != nil)
        else { return .providerUndetermined }
        guard snapshot.mergeStateStatus == "CLEAN", snapshot.mergeable == "MERGEABLE" else {
            return .providerBlocked
        }
        guard snapshot.baseRef != nil, snapshot.headCommit != nil else { return .providerUndetermined }
        if !snapshot.isMergeQueueEnabled && snapshot.allowedOptions.isEmpty { return .unsupported }
        return nil
    }

    private func mutation(_ confirmation: PullRequestMergeConfirmation, action: PullRequestMergeAction) throws -> ForgeRequest {
        struct Variables: Encodable {
            let input: Input
        }
        struct Input: Encodable {
            let clientMutationId: String
            let pullRequestId: String
            let expectedHeadOid: String
            let mergeMethod: String?
            let commitHeadline: String?
            let commitBody: String?
            let jump: Bool?
        }
        let target = confirmation.target
        let method: String?
        let headline: String?
        let body: String?
        let jump: Bool?
        let document: String
        switch (confirmation.kind, action) {
        case (.merge, .merge(let choice, let title, let message)):
            guard confirmation.options.contains(where: { $0.method == choice }) else {
                throw PullRequestWriteError.unsupported
            }
            guard choice != .rebase || (title == nil && message == nil),
                title.map({ !$0.trimmingCharacters(in: .whitespaces).isEmpty && $0.utf8.count <= 512 && !$0.contains(where: \.isNewline) })
                    ?? true,
                message.map({ $0.utf8.count <= 50_000 && !$0.utf8.contains(0) }) ?? true,
                title.map({ !$0.utf8.contains(0) }) ?? true
            else { throw PullRequestWriteError.invalidDraft }
            method = choice.rawValue
            headline = title
            body = message
            jump = nil
            document = PullRequestMergeProvider.mergeDocument
        case (.queue, .joinQueue):
            method = nil
            headline = nil
            body = nil
            jump = false
            document = PullRequestMergeProvider.queueDocument
        default:
            throw PullRequestWriteError.unsupported
        }
        let input = Input(
            clientMutationId: confirmation.id.uuidString, pullRequestId: target.pullRequestID,
            expectedHeadOid: target.headOID, mergeMethod: method, commitHeadline: headline, commitBody: body, jump: jump
        )
        return .graphQL(
            document: document, variables: try JSONEncoder().encode(Variables(input: input)),
            mutation: true, resourceKey: target.resource + "/merge-action")
    }

    private func responseOutcome(_ data: Data, confirmation: PullRequestMergeConfirmation) -> PullRequestMergeOutcome {
        let target = confirmation.target
        guard
            let envelope = try? JSONDecoder().decode(
                PullRequestMergeProvider.Envelope<PullRequestMergeProvider.Receipt>.self, from: data
            )
        else { return .uncertain }
        if envelope.refused, envelope.data?.mergePullRequest == nil, envelope.data?.enqueuePullRequest == nil {
            return .refused
        }
        guard envelope.errors?.isEmpty ?? true else { return .uncertain }
        switch confirmation.kind {
        case .merge:
            guard let receipt = envelope.data?.mergePullRequest, receipt.clientMutationId == confirmation.id.uuidString,
                let pull = receipt.pullRequest,
                (try? target.verifyPullRequest(pull.target, requireRevision: false)) != nil,
                pull.baseRefName == confirmation.baseRef, pull.target.headRefOid == target.headOID
            else { return .uncertain }
            return pull.merged && pull.target.state == "MERGED" ? .merged(commitOID: pull.mergeCommit?.oid) : .pending
        case .queue:
            guard let receipt = envelope.data?.enqueuePullRequest, receipt.clientMutationId == confirmation.id.uuidString,
                let entry = receipt.mergeQueueEntry, let pull = entry.pullRequest,
                (try? target.verifyPullRequest(pull.target, requireRevision: false)) != nil,
                pull.baseRefName == confirmation.baseRef, pull.target.headRefOid == target.headOID,
                entry.headCommit.map({ $0.oid == target.headOID }) ?? true
            else { return .uncertain }
            if pull.merged, pull.target.state == "MERGED" { return .merged(commitOID: pull.mergeCommit?.oid) }
            return .queued(entry.knownPosition)
        }
    }

    private func observeConfirmedState(
        _ snapshot: PullRequestMergeProvider.Snapshot, target: PullRequestWriteTarget, baseRef: String?
    ) -> PullRequestMergeOutcome? {
        let key = target.collisionKey
        let progress = outstanding[key]
        let head = progress?.target.headOID ?? target.headOID
        guard snapshot.target.headRefOid == head, baseRef.map({ snapshot.baseRefName == $0 }) ?? true else {
            return nil
        }
        if snapshot.merged, snapshot.target.state == "MERGED" {
            outstanding.removeValue(forKey: key)
            return .merged(commitOID: snapshot.mergeCommit?.oid)
        }
        guard snapshot.target.state == "OPEN", snapshot.isInMergeQueue else { return nil }
        let position: PullRequestQueuePosition? = snapshot.mergeQueueEntry.flatMap { entry in
            (entry.headCommit.map({ $0.oid == head }) ?? true) ? entry.knownPosition : nil
        }
        if snapshot.mergeQueueEntry == nil || position != nil || progress == nil {
            outstanding[key] = Outstanding(
                target: progress?.target ?? target, baseRef: snapshot.baseRefName, state: .queued(position)
            )
        }
        return position.map(PullRequestMergeOutcome.queued) ?? .pending
    }

    private func recover(_ target: PullRequestWriteTarget, default fallback: PullRequestMergeOutcome) async
        -> PullRequestMergeOutcome
    {
        guard !Task.isCancelled, let state = try? await read(target, purpose: "reconcile") else { return fallback }
        return reconcileState(state, target: target)
    }

    private func reconcileState(_ state: PullRequestMergeProvider.Snapshot, target: PullRequestWriteTarget)
        -> PullRequestMergeOutcome
    {
        let key = target.collisionKey
        let progress = outstanding[key]
        if let progress, state.target.headRefOid != progress.target.headOID || state.target.state == "CLOSED" {
            outstanding.removeValue(forKey: key)
            return .refused
        }
        // A PR can be retargeted while queued. A completed merge confirms
        // the PR's state, regardless of who merged it or into which branch.
        let baseRef = state.merged && state.target.state == "MERGED" ? nil : progress?.baseRef
        if let outcome = observeConfirmedState(state, target: target, baseRef: baseRef) {
            return outcome
        }
        if let progress, case .queued = progress.state, !state.isInMergeQueue, state.target.state == "OPEN" {
            outstanding.removeValue(forKey: key)
            return .leftQueue
        }
        switch progress?.state {
        case .queued, .accepted: return .pending
        default: break
        }
        return .uncertain
    }

    private func invalidateReader(_ target: PullRequestWriteTarget) async {
        await ForgeClient.shared.invalidate(
            target.profile.id, resources: [target.resource + "/full", target.resource + "/probe"]
        )
    }
}
