import AppKit
import AwesoMuxCore
import DesignSystem
import Foundation
import SwiftUI

extension Notification.Name {
    static let openLivePullRequest = Notification.Name("awesoMux.openLivePullRequest")
    static let openSourceControlSettings = Notification.Name("awesoMux.openSourceControlSettings")
}

struct PullRequestBadgeOpenRequest: Sendable {
    let sessionID: TerminalSession.ID
    let paneID: TerminalPane.ID
    let repoRoot: String
    let match: ForgePullRequestMatch
}

enum PullRequestDocumentFailure: LocalizedError {
    case remotePane, invalidRepository, detachedHead, noMatchingPullRequest
    case ambiguousPullRequest, invalidSelection, sourceChanged, connectionRequired, invalidResponse

    var errorDescription: String? {
        switch self {
        case .remotePane:
            String(localized: "Pull requests require a local terminal pane.")
        case .invalidRepository:
            String(localized: "No local Git repository is available in this pane.")
        case .detachedHead:
            String(localized: "Check out a branch to open its pull request.")
        case .noMatchingPullRequest:
            String(localized: "No open pull request matches the current branch.")
        case .ambiguousPullRequest:
            String(localized: "More than one pull request may match the current branch.")
        case .invalidSelection:
            String(
                localized:
                    "Enter a pull request URL for the push, tracking or upstream repository. A number alone works when there is one target repository."
            )
        case .sourceChanged:
            String(localized: "The repository, connection, or terminal changed before the pull request opened.")
        case .connectionRequired:
            String(localized: "Verify the GitHub CLI account for this connection in Source Control settings.")
        case .invalidResponse:
            String(localized: "The provider returned an invalid pull request reference.")
        }
    }
}

@MainActor
struct PullRequestDocumentOpener {
    func open(
        session: TerminalSession,
        pane: TerminalPane,
        lookupDirectory: String?,
        pinned: PullRequestBadgeOpenRequest? = nil,
        selection: String?,
        ifStillCurrent: @MainActor @Sendable () -> Bool
    ) async throws -> PullRequestIdentity {
        guard pane.executionPlan == .local, pane.remotePresentationHost == nil else {
            throw PullRequestDocumentFailure.remotePane
        }
        let model = await Self.pathBar(pane: pane, session: session, lookupDirectory: lookupDirectory)
        guard let root = model.validatedRepoRootPath else { throw PullRequestDocumentFailure.invalidRepository }
        guard let branch = model.gitBranch, !branch.isEmpty else { throw PullRequestDocumentFailure.detachedHead }
        guard ifStillCurrent() else { throw PullRequestDocumentFailure.sourceChanged }

        let source = try await discover(root: root, branch: branch, pinned: pinned, ifStillCurrent: ifStillCurrent)
        let profiles = SourceControlProfiles.shared
        let catalogGeneration = profiles.generation
        guard ifStillCurrent() else { throw PullRequestDocumentFailure.sourceChanged }
        guard let account = source.head.profile.expectedAccount else {
            throw PullRequestDocumentFailure.connectionRequired
        }
        let resolved = try await resolve(source: source, session: session, pane: pane, pinned: pinned, selection: selection)
        let target = resolved.target
        let number = resolved.number
        let credential = resolved.credential

        let checked = await Self.pathBar(pane: pane, session: session, lookupDirectory: lookupDirectory)
        guard checked.validatedRepoRootPath == root,
            checked.gitBranch?.utf8.elementsEqual(branch.utf8) == true,
            try await ForgeDiscovery.source(repoRoot: root, branch: branch) == source
        else { throw PullRequestDocumentFailure.sourceChanged }
        if let credential,
            await ForgeClient.shared.currentCredentialGeneration(for: target.profile) != credential
        {
            throw PullRequestDocumentFailure.sourceChanged
        }
        try Task.checkCancellation()
        guard ifStillCurrent(), profiles.generation == catalogGeneration, profiles.isCurrent(target.profile) else {
            throw PullRequestDocumentFailure.sourceChanged
        }
        guard
            let identity = PullRequestIdentity(
                profileID: target.profile.id, host: target.profile.host,
                accountID: account.id, accountLogin: account.login, repository: target.slug, number: number
            )
        else { throw PullRequestDocumentFailure.invalidResponse }
        return identity
    }

    private func discover(
        root: String, branch: String, pinned: PullRequestBadgeOpenRequest?,
        ifStillCurrent: @MainActor @Sendable () -> Bool
    ) async throws -> ForgeDiscovery.Source {
        var source = try await ForgeDiscovery.source(repoRoot: root, branch: branch)
        let profiles = SourceControlProfiles.shared
        if pinned == nil, source.head.profile.allowsInitialAccountBinding {
            let initial = source
            let account = try await ForgeClient.shared.test(initial.head.profile)
            guard ifStillCurrent(), try await ForgeDiscovery.source(repoRoot: root, branch: branch) == initial else {
                throw PullRequestDocumentFailure.sourceChanged
            }
            let bound = try profiles.bindInitialAccount(account, to: initial.head.profile)
            source = try await ForgeDiscovery.source(repoRoot: root, branch: branch)
            guard source.head.profile == bound, source.head.slug == initial.head.slug,
                source.targets.map(\.slug) == initial.targets.map(\.slug)
            else { throw PullRequestDocumentFailure.sourceChanged }
        }
        return source
    }

    private struct Resolved {
        let target: ForgeRepository
        let number: Int
        let credential: UUID?
    }

    private func resolve(
        source: ForgeDiscovery.Source, session: TerminalSession, pane: TerminalPane,
        pinned: PullRequestBadgeOpenRequest?, selection: String?
    ) async throws -> Resolved {
        let target: ForgeRepository
        let number: Int
        let credential: UUID?
        if let pinned {
            let match = pinned.match
            guard pinned.sessionID == session.id, pinned.paneID == pane.id,
                pinned.repoRoot == source.root, match.head == source.head,
                match.headBranch.utf8.elementsEqual(source.branch.utf8),
                source.targets.contains(match.target)
            else { throw PullRequestDocumentFailure.sourceChanged }
            target = match.target
            number = match.number
            credential = match.credentialGeneration
        } else if let selection {
            (target, number) = try Self.selectedTarget(selection, source: source)
            // The exact target is chosen by the user. The reader verifies its
            // identity with the selected connection when it loads this tab.
            credential = nil
        } else {
            do {
                guard let match = try await ForgeDiscovery.pullRequest(source: source, intent: .explicit) else {
                    throw PullRequestDocumentFailure.noMatchingPullRequest
                }
                target = match.target
                number = match.number
                credential = match.credentialGeneration
            } catch ForgeDiscoveryError.ambiguousPullRequest {
                throw PullRequestDocumentFailure.ambiguousPullRequest
            }
        }
        return Resolved(target: target, number: number, credential: credential)
    }

    private static func pathBar(pane: TerminalPane, session: TerminalSession, lookupDirectory: String?) async -> TerminalPathBarModel {
        await Task.detached {
            TerminalPathBarModel.make(pane: pane, session: session, lookupDirectory: lookupDirectory)
        }.value
    }

    private static func selectedTarget(_ selection: String, source: ForgeDiscovery.Source) throws -> (ForgeRepository, Int) {
        let value = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        let numeric = value.hasPrefix("#") ? value.dropFirst() : value[...]
        if numeric.utf8.allSatisfy({ (48...57).contains($0) }), let number = Int(numeric), number > 0, source.targets.count == 1 {
            return (source.head, number)
        }
        let targets = source.targets
        guard let url = URLComponents(string: value), url.scheme?.lowercased() == "https",
            url.user == nil, url.password == nil, url.query == nil, url.fragment == nil
        else { throw PullRequestDocumentFailure.invalidSelection }
        let path = url.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        guard path.count == 5, path[0].isEmpty, path[3] == "pull",
            path[4].utf8.allSatisfy({ (48...57).contains($0) }),
            let number = Int(path[4]), number > 0
        else { throw PullRequestDocumentFailure.invalidSelection }
        let slug = "\(path[1])/\(path[2])".lowercased()
        guard
            let target = targets.first(where: {
                let host = URLComponents(string: "https://\($0.profile.host)")
                return slug == $0.slug && url.host?.lowercased() == host?.host?.lowercased()
                    && (url.port ?? 443) == (host?.port ?? 443)
            })
        else { throw PullRequestDocumentFailure.invalidSelection }
        return (target, number)
    }
}

private struct PullRequestSelectorSheet: View {
    let detail: String
    let mode: PullRequestSelectionPrompt.Mode
    let complete: (PullRequestSelectionPrompt.Choice?) -> Void
    @State var input: String
    @FocusState private var isInputFocused: Bool
    private var canSubmit: Bool { !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(mode.title)
                .awFont(AwFont.Interface.title)
                .accessibilityAddTraits(.isHeader)
            Text(detail)
                .awFont(AwFont.Interface.label)
                .fixedSize(horizontal: false, vertical: true)
            TextField(mode.placeholder, text: $input)
                .textFieldStyle(.roundedBorder)
                .focused($isInputFocused)
                .onSubmit {
                    if canSubmit { complete(.selection(input)) }
                }
            HStack {
                if mode == .checkout {
                    Button(String(localized: "Choose Worktree…")) { complete(.worktree) }
                        .awButtonStyle(.ghost)
                }
                Spacer()
                Button(String(localized: "Cancel")) { complete(nil) }
                    .keyboardShortcut(.cancelAction)
                    .awButtonStyle(.ghost)
                Button(
                    mode == .link
                        ? String(localized: "Link PR", comment: "Attach a pull request to the agent card without opening it.")
                        : String(localized: "Open")
                ) { complete(.selection(input)) }
                .keyboardShortcut(.defaultAction)
                .awButtonStyle(.primary)
                .disabled(!canSubmit)
            }
        }
        .dialogSurface(width: 470)
        .onAppear { isInputFocused = true }
    }
}

@MainActor
enum PullRequestSelectionPrompt {
    enum Choice {
        case selection(String)
        case worktree
    }

    enum Mode {
        case checkout, remote, link, issue

        var placeholder: String {
            switch self {
            case .checkout: String(localized: "Pull request number or URL")
            case .issue: String(localized: "Issue number or URL", comment: "Input placeholder for opening a GitHub issue")
            default: String(localized: "Pull request URL")
            }
        }

        var title: String {
            switch self {
            case .link:
                String(localized: "Link Pull Request", comment: "Title of the dialog for adding a pull request to an agent card.")
            case .issue:
                String(localized: "Open GitHub Issue", comment: "Title of the dialog for opening an issue tab")
            default:
                String(localized: "Open Pull Request")
            }
        }
    }

    static func choose(detail: String, initialValue: String?, mode: Mode = .checkout) async -> Choice? {
        guard let window = AppDialog.sheetOwner, await AppDialog.waitForSheetSlot(on: window) else { return nil }
        var result: Choice?
        let panel = AwModal(title: mode.title) { finish in
            PullRequestSelectorSheet(
                detail: detail, mode: mode,
                complete: { choice in
                    result = choice
                    finish(choice == nil ? .cancel : .OK)
                }, input: initialValue ?? ""
            )
            .dialogAppearance()
        }
        guard await panel.run(on: window) == .OK else { return nil }
        return result
    }
}
