import AwesoMuxCore
import Foundation

extension PullRequestConversationWriter {
    enum ConnectionKeys: String, CodingKey { case nodes }

    enum PullKeys: String, CodingKey {
        case body, locked, viewerCanUpdate, comments
    }

    struct Extensions: Decodable { let code: String? }

    struct GraphError: Decodable {
        let type: String?
        let extensions: Extensions?
    }

    struct Author: Decodable {
        let databaseId: Int?
        let login: String
    }

    struct PullRequest: Decodable {
        let target: ProviderPullRequestTarget
        let body: String?
        let locked: Bool
        let viewerCanUpdate: Bool
        let comments: CommentConnection?

        init(from decoder: Decoder) throws {
            target = try ProviderPullRequestTarget(from: decoder)
            let container = try decoder.container(keyedBy: PullKeys.self)
            body = try container.decodeIfPresent(String.self, forKey: .body)
            locked = try container.decode(Bool.self, forKey: .locked)
            viewerCanUpdate = try container.decode(Bool.self, forKey: .viewerCanUpdate)
            comments = try container.decodeIfPresent(CommentConnection.self, forKey: .comments)
        }
    }

    struct UpdatedDescription: Decodable {
        let id: String
        let body: String
    }

    struct CommentEdge: Decodable {
        let node: CommentRecord?
    }

    struct Payload: Decodable {
        let clientMutationId: String?
        let pullRequest: UpdatedDescription?
        let subject: Node?
        let commentEdge: CommentEdge?
        let comment: CommentRecord?
        let thread: InspectedThread?
    }

    struct Envelope<Value: Decodable>: Decodable {
        let data: Value?
        let errors: [GraphError]?
    }

    struct Node: Decodable {
        let id: String
    }

    struct CommentConnection: Decodable {
        let nodes: [CommentRecord]

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: ConnectionKeys.self)
            nodes = try values.decode([CommentRecord?].self, forKey: .nodes).compactMap { $0 }
        }
    }

    struct CommentRecord: Decodable {
        let id: String
        let databaseId: Int?
        let author: Author?
        let body: String
        let url: String?
        let createdAt: String
        let viewerCanUpdate: Bool?
        let pullRequest: Node?
        let replyTo: Node?

        func readerComment(target: PullRequestWriteTarget) -> PullRequestComment {
            PullRequestComment(
                id: id, databaseID: databaseId, author: author?.login, body: body,
                url: target.commentURL(url), createdAt: createdAt,
                viewerCanUpdate: viewerCanUpdate, replyToID: replyTo?.id
            )
        }
    }

    struct Inspection: Decodable {
        let pull: PullRequest
        let thread: InspectedThread?
    }

    struct InspectedThread: Decodable {
        let id: String
        let pullRequest: Node
        let isResolved: Bool
        let viewerCanReply: Bool?
        let viewerCanResolve: Bool
        let viewerCanUnresolve: Bool
        let root: CommentConnection?
        let recent: CommentConnection?

        var update: PullRequestConversationUpdate {
            .thread(
                threadID: id, resolved: isResolved,
                viewerCanResolve: viewerCanResolve, viewerCanUnresolve: viewerCanUnresolve
            )
        }
    }

    struct MutationResult: Decodable {
        let result: Payload?
    }
}
