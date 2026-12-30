import AwesoMuxCore

extension PullRequestConversationWriter {
    func checkAdmission(
        _ action: PullRequestConversationAction, before: Inspection
    ) throws -> PullRequestConversationOutcome? {
        switch action {
        case .editDescription(let original, let replacement):
            return try checkDescription(before.pull, original: original, replacement: replacement)
        case .comment:
            // Locked conversations require capabilities that this provider does not expose.
            guard !before.pull.locked else { throw PullRequestWriteError.permission }
        case .reply(let thread, _):
            guard before.thread?.viewerCanReply == true else { throw PullRequestWriteError.permission }
            guard let parent = thread.comments.first, parent.replyToID == nil,
                before.thread?.root?.nodes.first?.id == parent.id
            else { throw PullRequestWriteError.targetChanged }
        case .setThreadResolved(let thread, let resolved):
            return try checkResolution(thread, resolved: resolved, before: before)
        }
        return nil
    }

    private func checkDescription(
        _ pull: PullRequest, original: String, replacement: String
    ) throws -> PullRequestConversationOutcome? {
        guard pull.viewerCanUpdate else { throw PullRequestWriteError.permission }
        guard let body = pull.body else { throw PullRequestWriteError.verificationFailed }
        guard body.utf8.elementsEqual(original.utf8) else {
            return .bodyConflict(current: body, draft: replacement)
        }
        if body.utf8.elementsEqual(replacement.utf8) { return .applied(.description(body)) }
        return nil
    }

    private func checkResolution(
        _ thread: PullRequestReviewThread, resolved: Bool, before: Inspection
    ) throws -> PullRequestConversationOutcome? {
        guard let checked = before.thread else { throw PullRequestWriteError.targetChanged }
        if checked.isResolved == resolved { return .applied(checked.update) }
        guard checked.isResolved == thread.isResolved else { throw PullRequestWriteError.revisionChanged }
        guard resolved ? checked.viewerCanResolve : checked.viewerCanUnresolve else {
            throw PullRequestWriteError.permission
        }
        return nil
    }
}
