import AwesoMuxCore
import Foundation

struct IssueReader {
    struct Entry: Decodable, Sendable {
        struct Author: Decodable, Sendable { let login: String }
        struct Label: Decodable, Sendable { let name: String }
        struct PullRequest: Decodable, Sendable {}

        let title: String
        let state: String
        let user: Author?
        let createdAt: Date
        let body: String?
        let labels: [Label]
        let comments: Int
        let htmlUrl: URL
        let pullRequest: PullRequest?
    }

    struct Comment: Decodable, Identifiable, Sendable {
        let id: Int
        let user: Entry.Author?
        let body: String?
        let createdAt: Date
    }

    enum Result: Sendable {
        case issue(Entry)
        case pullRequest(PullRequestIdentity)
        case transferred(URL)
    }

    let identity: IssueIdentity
    let profile: SourceControlProfile
    var client: ForgeClient = .shared

    private var path: String { "/repos/\(identity.repository)/issues/\(identity.number)" }
    static let pageSize = 20
    static let maximumPages = 10
    static let maximumBodyLength = 32_000
    static let maximumCommentLength = 8_000

    static func decode<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> Value {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: data)
    }

    func read(fresh: Bool, intent: ForgeIntent = .explicit) async throws -> (Result, UUID) {
        try requireAccount()
        let reply: (data: Data, credentialGeneration: UUID)
        do {
            reply = try await client.requestWithIdentity(
                profile, request: .rest(path: path, minimumAge: 30), intent: intent, fresh: fresh
            )
        } catch ForgeError.providerStatus(301), ForgeError.providerStatus(302),
            ForgeError.providerStatus(307), ForgeError.providerStatus(308)
        {
            // The API redirect points at JSON. GitHub's website forwards the original link.
            guard let generation = await client.currentCredentialGeneration(for: profile) else { throw ForgeError.profileChanged }
            return (.transferred(identity.webURL), generation)
        }
        let entry = try Self.decode(Entry.self, from: reply.data)
        return (try result(for: entry), reply.credentialGeneration)
    }

    func result(for entry: Entry) throws -> Result {
        if entry.pullRequest != nil {
            guard let account = identity.account,
                let pull = PullRequestIdentity(
                    profileID: account.profileID, host: identity.host,
                    accountID: account.id, accountLogin: account.login, repository: identity.repository, number: identity.number
                )
            else { throw ForgeError.invalidRequest }
            if entry.htmlUrl != pull.webURL {
                guard let link = TerminalPRLink(recognizing: entry.htmlUrl), link.host == identity.host else {
                    throw ForgeError.invalidRequest
                }
                if link.url != pull.webURL { return .transferred(link.url) }
            }
            return .pullRequest(pull)
        }
        guard let destination = IssueIdentity(url: entry.htmlUrl) else { throw ForgeError.invalidRequest }
        if destination.webURL != identity.webURL {
            return .transferred(destination.webURL)
        }
        return .issue(entry)
    }

    func comments(
        page: Int, generation: UUID, fresh: Bool, intent: ForgeIntent = .explicit
    ) async throws -> [Comment] {
        try requireAccount()
        guard (1...Self.maximumPages).contains(page) else { throw ForgeError.invalidRequest }
        let reply = try await client.requestWithIdentity(
            profile,
            request: .rest(
                path: path + "/comments",
                query: [.init(name: "per_page", value: String(Self.pageSize)), .init(name: "page", value: String(page))],
                minimumAge: 30, optionalDetail: true
            ),
            intent: intent, requiredCredentialGeneration: generation, fresh: fresh
        )
        return try Self.decode([Comment].self, from: reply.data)
    }

    private func requireAccount() throws {
        guard let account = identity.account, account.profileID == profile.id, identity.host == profile.host,
            let expected = profile.expectedAccount, account.id == expected.id, account.login == expected.login.lowercased()
        else { throw ForgeError.accountMismatch }
    }
}
