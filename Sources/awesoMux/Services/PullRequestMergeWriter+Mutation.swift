import Foundation

extension PullRequestMergeWriter {
    func mutation(_ confirmation: PullRequestMergeConfirmation, action: PullRequestMergeAction) throws -> ForgeRequest {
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
}
