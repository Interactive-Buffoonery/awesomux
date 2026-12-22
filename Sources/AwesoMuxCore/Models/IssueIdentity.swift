import Foundation

enum GitHubDocumentTarget {
    static func validHost(_ host: String) -> Bool {
        guard host.utf8.count <= 259,
            let target = URLComponents(string: "https://\(host)"),
            let name = target.host,
            target.port.map({ (1...65_535).contains($0) }) ?? true,
            name + (target.port.map { ":\($0)" } ?? "") == host,
            name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                $0.range(of: "^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\\z", options: .regularExpression) != nil
            })
        else { return false }
        return true
    }

    static func validRepository(_ repository: String) -> Bool {
        let path = repository.split(separator: "/", omittingEmptySubsequences: false)
        return path.count == 2
            && path.allSatisfy({
                $0 != "." && $0 != ".."
                    && $0.range(of: "^[a-zA-Z0-9_.-]{1,100}\\z", options: .regularExpression) != nil
            })
    }

    static func validLogin(_ login: String) -> Bool {
        login.range(of: "^[a-zA-Z0-9_-]{1,100}\\z", options: .regularExpression) != nil
    }
}

public struct IssueIdentity: Codable, Hashable, Sendable {
    public struct Account: Codable, Hashable, Sendable {
        public let profileID: UUID
        public let id: Int
        public let login: String

        public init(profileID: UUID, id: Int, login: String) {
            self.profileID = profileID
            self.id = id
            self.login = login.lowercased()
        }
    }

    public let host: String
    public let repository: String
    public let number: Int
    public let account: Account?

    public var webURL: URL { URL(string: "https://\(host)/\(repository)/issues/\(number)")! }
    public var tabTitle: String { String(localized: "Issue #\(String(number))", comment: "Tab title with the GitHub issue number") }

    public init?(url: URL, account: Account? = nil) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
            parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
            parts.query == nil, parts.fragment == nil, let name = parts.host
        else { return nil }
        let path = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        guard path.count == 5, path.first == "", path[3] == "issues",
            let number = Int(path[4]), String(number) == path[4]
        else { return nil }
        let host = name.lowercased() + (parts.port.flatMap { $0 == 443 ? nil : ":\($0)" } ?? "")
        self.init(host: host, repository: "\(path[1])/\(path[2])", number: number, account: account)
    }

    public init?(host: String, repository: String, number: Int, account: Account? = nil) {
        guard GitHubDocumentTarget.validHost(host), GitHubDocumentTarget.validRepository(repository), number > 0,
            account.map({ $0.id > 0 && GitHubDocumentTarget.validLogin($0.login) }) ?? true
        else { return nil }
        self.host = host
        self.repository = repository.lowercased()
        self.number = number
        self.account = account.map { Account(profileID: $0.profileID, id: $0.id, login: $0.login) }
    }

    private enum CodingKeys: String, CodingKey { case host, repository, number, account }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard
            let identity = try Self(
                host: fields.decode(String.self, forKey: .host),
                repository: fields.decode(String.self, forKey: .repository),
                number: fields.decode(Int.self, forKey: .number),
                account: fields.decodeIfPresent(Account.self, forKey: .account)
            )
        else {
            throw DecodingError.dataCorruptedError(forKey: .repository, in: fields, debugDescription: "Invalid issue identity")
        }
        self = identity
    }
}

public struct IssueViewPosition: Codable, Hashable, Sendable {
    public let offset: Double
    public let discussionPage: Int?

    public init(offset: Double = 0, discussionPage: Int? = nil) {
        self.offset = offset.isFinite ? max(0, offset) : 0
        self.discussionPage = discussionPage.map { max(0, $0) }
    }

    private enum CodingKeys: String, CodingKey { case offset, discussionPage }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            offset: (try? fields.decode(Double.self, forKey: .offset)) ?? 0,
            discussionPage: try? fields.decode(Int.self, forKey: .discussionPage)
        )
    }
}
