import Foundation

/// A document tab, not a terminal pane. Agent, remote, and shell state lives
/// on `TerminalPane`.
public struct DocumentPane: Identifiable, Hashable, Sendable {
    public let id: UUID
    public var fileURL: URL
    public var title: String
    /// Send/stage target. It may dangle after terminal close; callers validate
    /// it and fail closed rather than falling back to the active pane.
    public var associatedTerminalPaneID: TerminalPane.ID?
    /// Non-nil when `fileURL` is implementation storage for a remote Markdown
    /// resource. The typed identity, never the cache URL, is its provenance.
    public internal(set) var remoteResourceIdentity: ResourceIdentity?
    public internal(set) var remoteReadPolicy: RemoteDocumentReadPolicy
    /// Non-nil when `fileURL` is an awesoMux-rendered agent transcript. Like
    /// `remoteResourceIdentity`, the typed identity is the provenance and the
    /// cache URL is only implementation storage.
    public internal(set) var agentTranscriptIdentity: AgentTranscriptIdentity?
    /// Non-nil when `fileURL` is an awesoMux-rendered branch diff. Same shape
    /// as the two above: the typed identity is the provenance and the cache URL
    /// is only implementation storage.
    public internal(set) var branchChangesIdentity: BranchChangesIdentity?
    public private(set) var issueIdentity: IssueIdentity?
    public internal(set) var issueViewPosition: IssueViewPosition?
    public private(set) var pullRequestIdentity: PullRequestIdentity?
    public internal(set) var pullRequestViewState: PullRequestViewState?
    /// An explicit pull request or issue open can trigger a read. Restoring snapshots never creates one.
    public internal(set) var pullRequestOpenRequestID: UUID?
    /// Durable fail-closed ownership marker. Unlike the typed identities, this
    /// has an `.unknown` fallback specifically for forward-written snapshots.
    public internal(set) var generatedDocumentKind: GeneratedDocumentKind?

    /// Remote provenance, and nothing else.
    ///
    /// Three consumers read this as exactly that — `documentNudgeTarget`'s
    /// `.readOnlyRemoteSnapshot` denial, `WorkspacePaneCapabilities`' fold of
    /// `remoteProvenance` across a whole group, and copy that names remote
    /// hosts. A locally generated read-only document must therefore NOT widen
    /// it: doing so would disable the send bar on the transcript pane itself
    /// and strip `localFileAccess` from unrelated local tabs sharing the group.
    /// Non-editability is `isEditable`.
    public var isReadOnlySnapshot: Bool {
        remoteResourceIdentity != nil
    }

    /// Whether the user may change what this tab shows — write annotations into
    /// its file, or navigate it to a different file.
    ///
    /// False for every kind of document awesoMux owns rather than the user: a
    /// remote snapshot (whose edits could never reach the real file), a
    /// rendered agent transcript, and a rendered branch diff (both of whose
    /// files are regenerable cache, so an annotation written there is silently
    /// lost at the next render or prune).
    public var isEditable: Bool {
        remoteResourceIdentity == nil && generatedDocumentKind == nil
    }

    public var remoteSnapshotOrigin: String? {
        remoteResourceIdentity?.remoteDisplayOrigin
    }

    public init(
        id: UUID = UUID(),
        fileURL: URL,
        title: String,
        associatedTerminalPaneID: TerminalPane.ID? = nil,
        remoteResourceIdentity: ResourceIdentity? = nil,
        remoteReadPolicy: RemoteDocumentReadPolicy = .declaredIdentity,
        agentTranscriptIdentity: AgentTranscriptIdentity? = nil,
        branchChangesIdentity: BranchChangesIdentity? = nil,
        generatedDocumentKind: GeneratedDocumentKind? = nil
    ) {
        self.id = id
        self.fileURL = fileURL
        self.title = title
        self.associatedTerminalPaneID = associatedTerminalPaneID
        self.agentTranscriptIdentity = agentTranscriptIdentity
        self.branchChangesIdentity = branchChangesIdentity
        self.generatedDocumentKind =
            if agentTranscriptIdentity != nil {
                .agentTranscript
            } else if branchChangesIdentity != nil {
                .branchChanges
            } else {
                generatedDocumentKind
            }
        // Runtime construction is a trusted programming boundary. Persisted
        // identities use the throwing Codable path before reaching this invariant.
        precondition(
            remoteResourceIdentity?.isSupportedRemoteMarkdownSnapshot != false,
            "A remote document requires a valid remote Markdown identity"
        )
        self.remoteResourceIdentity = remoteResourceIdentity
        self.remoteReadPolicy = remoteReadPolicy
    }

    public init(
        id: UUID = UUID(),
        identity: PullRequestIdentity,
        associatedTerminalPaneID: TerminalPane.ID? = nil,
        viewState: PullRequestViewState = .init()
    ) {
        self.init(
            id: id,
            fileURL: identity.webURL,
            title: identity.tabTitle,
            associatedTerminalPaneID: associatedTerminalPaneID,
            generatedDocumentKind: .pullRequest
        )
        pullRequestIdentity = identity
        pullRequestViewState = viewState
    }

    public init(
        id: UUID = UUID(), identity: IssueIdentity, associatedTerminalPaneID: TerminalPane.ID? = nil,
        viewPosition: IssueViewPosition? = nil
    ) {
        self.init(
            id: id, fileURL: identity.webURL, title: identity.tabTitle,
            associatedTerminalPaneID: associatedTerminalPaneID, generatedDocumentKind: .githubIssue
        )
        issueIdentity = identity
        issueViewPosition = viewPosition
    }

    func reminted() -> DocumentPane {
        if let issueIdentity {
            return DocumentPane(
                identity: issueIdentity, associatedTerminalPaneID: associatedTerminalPaneID, viewPosition: issueViewPosition)
        }
        if let pullRequestIdentity {
            return DocumentPane(
                identity: pullRequestIdentity, associatedTerminalPaneID: associatedTerminalPaneID,
                viewState: pullRequestViewState ?? .init()
            )
        }
        return DocumentPane(
            fileURL: fileURL, title: title, associatedTerminalPaneID: associatedTerminalPaneID,
            remoteResourceIdentity: remoteResourceIdentity, remoteReadPolicy: remoteReadPolicy,
            agentTranscriptIdentity: agentTranscriptIdentity, branchChangesIdentity: branchChangesIdentity,
            generatedDocumentKind: generatedDocumentKind
        )
    }
}
