import Foundation

/// Durable provider identity. Branches, credentials, and rendered content are runtime state.
public struct PullRequestIdentity: Codable, Hashable, Sendable {
    public let profileID: UUID
    public let host: String
    public let accountID: Int
    public let accountLogin: String
    public let repository: String
    public let number: Int

    public var webURL: URL {
        URL(string: "https://\(host)/\(repository)/pull/\(number)")!
    }

    public var tabTitle: String { String(localized: "PR #\(String(number))", comment: "Tab title with the pull request number") }

    public init?(profileID: UUID, host: String, accountID: Int, accountLogin: String, repository: String, number: Int) {
        let host = host.lowercased()
        let path = repository.split(separator: "/", omittingEmptySubsequences: false)
        guard host.utf8.count <= 259,
            let target = URLComponents(string: "https://\(host)"),
            let name = target.host,
            target.port.map({ (1...65_535).contains($0) }) ?? true,
            name + (target.port.map { ":\($0)" } ?? "") == host,
            name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                $0.range(of: "^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\\z", options: .regularExpression) != nil
            }),
            accountID > 0, number > 0,
            accountLogin.range(of: "^[a-zA-Z0-9_-]{1,100}\\z", options: .regularExpression) != nil,
            path.count == 2,
            path.allSatisfy({
                $0 != "." && $0 != ".."
                    && $0.range(of: "^[a-zA-Z0-9_.-]{1,100}\\z", options: .regularExpression) != nil
            })
        else { return nil }
        self.profileID = profileID
        self.host = host
        self.accountID = accountID
        self.accountLogin = accountLogin.lowercased()
        self.repository = repository.lowercased()
        self.number = number
    }

    private enum CodingKeys: String, CodingKey {
        case version, profileID, host, accountID, accountLogin, repository, number
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard try container.decode(Int.self, forKey: .version) == 1,
            let identity = try Self(
                profileID: container.decode(UUID.self, forKey: .profileID),
                host: container.decode(String.self, forKey: .host),
                accountID: container.decode(Int.self, forKey: .accountID),
                accountLogin: container.decode(String.self, forKey: .accountLogin),
                repository: container.decode(String.self, forKey: .repository),
                number: container.decode(Int.self, forKey: .number)
            )
        else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Invalid pull request identity")
            )
        }
        self = identity
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(1, forKey: .version)
        try container.encode(profileID, forKey: .profileID)
        try container.encode(host, forKey: .host)
        try container.encode(accountID, forKey: .accountID)
        try container.encode(accountLogin, forKey: .accountLogin)
        try container.encode(repository, forKey: .repository)
        try container.encode(number, forKey: .number)
    }
}

public struct PullRequestViewState: Codable, Hashable, Sendable {
    public enum View: String, Codable, Hashable, Sendable { case pullRequest, changes }
    public enum Section: String, Codable, Hashable, Sendable { case description, checks, conversation }

    public let view: View
    public let section: Section
    public let anchor: String?

    public init(view: View = .pullRequest, section: Section = .description, anchor: String? = nil) {
        self.view = view
        self.section = section
        self.anchor = anchor.flatMap {
            $0.range(of: "^[A-Za-z0-9_-]{1,96}\\z", options: .regularExpression) == nil ? nil : $0
        }
    }

    private enum CodingKeys: String, CodingKey { case view, section, anchor }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            view: (try? container.decode(View.self, forKey: .view)) ?? .pullRequest,
            section: (try? container.decode(Section.self, forKey: .section)) ?? .description,
            anchor: try? container.decode(String.self, forKey: .anchor)
        )
    }
}
