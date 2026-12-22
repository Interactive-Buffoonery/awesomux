import AwesoMuxCore
import Foundation

@MainActor
enum IssueDocumentOpener {
    static func bound(_ issue: IssueIdentity) -> IssueIdentity {
        guard let target = try? SourceControlProfiles.shared.resolve(remote: "https://\(issue.host)/\(issue.repository)"),
            target.profile.host == issue.host, target.slug == issue.repository
        else { return issue }
        return bound(issue, to: target.profile)
    }

    static func profile(for issue: IssueIdentity) -> SourceControlProfile? {
        guard let account = issue.account else { return nil }
        return SourceControlProfiles.shared.profiles.first {
            $0.id == account.profileID && $0.host == issue.host
                && $0.expectedAccount?.id == account.id && $0.expectedAccount?.login.lowercased() == account.login
        }
    }

    static func resolve(_ input: String, session: TerminalSession, pane: TerminalPane) async -> IssueIdentity? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: value), let issue = IssueIdentity(url: url) { return bound(issue) }
        let digits = value.hasPrefix("#") ? value.dropFirst() : value[...]
        guard digits.utf8.allSatisfy({ (48...57).contains($0) }), let number = Int(digits), number > 0,
            pane.executionPlan == .local, pane.remotePresentationHost == nil
        else { return nil }
        let path = await Task.detached {
            TerminalPathBarModel.make(pane: pane, session: session, lookupDirectory: nil)
        }.value
        guard let root = path.validatedRepoRootPath, let branch = path.gitBranch,
            let source = try? await ForgeDiscovery.source(repoRoot: root, branch: branch), source.targets.count == 1,
            let issue = IssueIdentity(host: source.head.profile.host, repository: source.head.slug, number: number)
        else { return nil }
        return bound(issue, to: source.head.profile)
    }

    private static func bound(_ issue: IssueIdentity, to profile: SourceControlProfile) -> IssueIdentity {
        guard let account = profile.expectedAccount else { return issue }
        return IssueIdentity(
            host: issue.host, repository: issue.repository, number: issue.number,
            account: .init(profileID: profile.id, id: account.id, login: account.login)
        ) ?? issue
    }
}
