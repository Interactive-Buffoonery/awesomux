import AwesoMuxCore
import Foundation

/// Verified target captured from the reader at the time the user requests an action.
struct PullRequestWriteCollisionKey: Hashable, Sendable {
    let host: String
    let accountID: Int
    let pullRequestID: String

    init(_ identity: PullRequestIdentity, pullRequestID: String) {
        let host = identity.host
        self.host = host.hasSuffix(":443") ? String(host.dropLast(4)) : host
        accountID = identity.accountID
        self.pullRequestID = pullRequestID
    }
}

struct PullRequestWriteTarget: Sendable {
    let identity: PullRequestIdentity
    let repositoryID: String
    let pullRequestID: String
    let profile: SourceControlProfile
    let credentialGeneration: UUID
    let headOID: String
    let baseOID: String
    let state: PullRequestSummary.State

    var collisionKey: PullRequestWriteCollisionKey {
        PullRequestWriteCollisionKey(identity, pullRequestID: pullRequestID)
    }

    var resource: String { "\(identity.repository)#\(identity.number)" }

    @MainActor
    init(identity: PullRequestIdentity, summary: PullRequestSummary, credentialGeneration: UUID) throws {
        guard let profile = SourceControlProfiles.shared.profiles.first(where: { $0.id == identity.profileID }),
            profile.host == identity.host,
            let account = profile.expectedAccount, account.id == identity.accountID,
            account.login.caseInsensitiveCompare(identity.accountLogin) == .orderedSame
        else { throw PullRequestWriteError.connectionChanged }
        guard summary.number == identity.number,
            Self.matchesProviderURL(summary.url, identity: identity, comment: false),
            !summary.id.isEmpty, !summary.repositoryID.isEmpty,
            !summary.headOID.isEmpty, !summary.baseOID.isEmpty
        else { throw PullRequestWriteError.targetChanged }

        self.identity = identity
        repositoryID = summary.repositoryID
        pullRequestID = summary.id
        self.profile = profile
        self.credentialGeneration = credentialGeneration
        headOID = summary.headOID
        baseOID = summary.baseOID
        state = summary.state
    }

    func verifyCurrentCredential() async throws {
        guard await ForgeClient.shared.currentCredentialGeneration(for: profile) == credentialGeneration else {
            throw PullRequestWriteError.connectionChanged
        }
    }

    func verifyPullRequest(_ record: ProviderPullRequestTarget, requireRevision: Bool) throws {
        guard record.id == pullRequestID,
            record.number == identity.number,
            record.repository.id == repositoryID,
            record.repository.nameWithOwner.caseInsensitiveCompare(identity.repository) == .orderedSame,
            let url = URL(string: record.url), Self.matchesProviderURL(url, identity: identity, comment: false)
        else { throw PullRequestWriteError.targetChanged }
        if requireRevision, record.headRefOid != headOID || record.baseRefOid != baseOID || record.state != state.rawValue {
            throw PullRequestWriteError.revisionChanged
        }
    }

    func commentURL(_ value: String?) -> URL? {
        guard let value, let url = URL(string: value), Self.matchesProviderURL(url, identity: identity, comment: true) else {
            return nil
        }
        return url
    }

    private static func matchesProviderURL(_ url: URL, identity: PullRequestIdentity, comment: Bool) -> Bool {
        guard let candidate = URLComponents(url: url, resolvingAgainstBaseURL: false),
            let destination = URLComponents(url: identity.webURL, resolvingAgainstBaseURL: false),
            candidate.scheme == "https", candidate.host?.lowercased() == destination.host?.lowercased(),
            (candidate.port ?? 443) == (destination.port ?? 443),
            candidate.user == nil, candidate.password == nil, candidate.query == nil
        else { return false }
        if comment {
            let pathMatches =
                candidate.percentEncodedPath.caseInsensitiveCompare(destination.percentEncodedPath) == .orderedSame
                || candidate.percentEncodedPath.caseInsensitiveCompare(destination.percentEncodedPath + "/files") == .orderedSame
            guard pathMatches, let fragment = candidate.percentEncodedFragment else { return false }
            return fragment.range(of: "^(issuecomment-|discussion_r|r)[0-9]+\\z", options: .regularExpression) != nil
        }
        return candidate.percentEncodedPath.caseInsensitiveCompare(destination.percentEncodedPath) == .orderedSame
            && candidate.fragment == nil
    }
}

struct ProviderPullRequestTarget: Decodable, Sendable {
    struct Repository: Decodable, Sendable {
        let id: String
        let nameWithOwner: String
    }

    let id: String
    let number: Int
    let url: String
    let repository: Repository
    let headRefOid: String
    let baseRefOid: String
    let state: String
}

enum PullRequestWriteError: LocalizedError, Sendable {
    case connectionChanged, targetChanged, revisionChanged, permission, invalidDraft, alreadySubmitting
    case expiredConfirmation, unresolvedPreviousWrite, unsupported, refused, verificationFailed
    case paused(until: Date?)

    var errorDescription: String? {
        switch self {
        case .connectionChanged:
            String(localized: "The connection changed. Verify the account before submitting.")
        case .targetChanged:
            String(localized: "The provider target changed. Open the pull request again before submitting.")
        case .revisionChanged:
            String(localized: "The pull request changed. Refresh it before submitting.")
        case .permission:
            String(localized: "This account does not have permission for that action.")
        case .invalidDraft:
            String(localized: "Enter text within the provider’s supported size.")
        case .alreadySubmitting:
            String(localized: "An action is already being submitted for this pull request.")
        case .expiredConfirmation:
            String(localized: "This submission expired. Review it again before submitting.")
        case .unresolvedPreviousWrite:
            String(localized: "Check the previous action on GitHub before submitting again.")
        case .unsupported:
            String(localized: "This connection does not support the requested action. Open it on GitHub.")
        case .refused:
            String(localized: "GitHub refused this action. Your draft is still available.")
        case .verificationFailed:
            String(localized: "The provider could not verify this action. Refresh the pull request and try again.")
        case .paused(let until):
            until.map { String(localized: "The connection is paused until \($0.formatted()).") }
                ?? String(localized: "The connection is temporarily paused.")
        }
    }
}
