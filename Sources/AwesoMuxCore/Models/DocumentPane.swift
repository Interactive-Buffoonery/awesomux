import Foundation

/// Durable ownership for documents whose backing file is regenerable app
/// storage. This stays present even when a newer or corrupted typed identity
/// cannot be decoded, so tolerant restoration never turns cache content into
/// an editable user document.
public enum GeneratedDocumentKind: String, Codable, Hashable, Sendable {
    case agentTranscript
    case branchChanges
    case pullRequest
    case githubIssue
    case unknown

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self = Self(rawValue: (try? container.decode(String.self)) ?? "") ?? .unknown
    }
}

/// Durable read consent is separate from host/path provenance.
public enum RemoteDocumentReadPolicy: String, Codable, Hashable, Sendable {
    case declaredIdentity
    case confirmationRequired

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self = Self(rawValue: (try? container.decode(String.self)) ?? "") ?? .confirmationRequired
    }

    public func preservingRestriction(of other: Self) -> Self {
        self == .confirmationRequired || other == .confirmationRequired
            ? .confirmationRequired : .declaredIdentity
    }
}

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

extension DocumentPane: Codable {
    private enum CodingKeys: String, CodingKey {
        case id
        case fileURL
        case title
        case associatedTerminalPaneID
        case remoteResourceIdentity
        case remoteReadPolicy
        case remoteSnapshotOrigin
        case agentTranscriptIdentity
        case branchChangesIdentity
        case generatedDocumentKind
        case pullRequestIdentity
        case issueIdentity, issueViewPosition
        case pullRequestViewState
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try? container.decode(GeneratedDocumentKind.self, forKey: .generatedDocumentKind)
        if container.contains(.issueIdentity) || kind == .githubIssue {
            self.init(
                id: try container.decode(UUID.self, forKey: .id),
                identity: try container.decode(IssueIdentity.self, forKey: .issueIdentity),
                associatedTerminalPaneID: try container.decodeIfPresent(TerminalPane.ID.self, forKey: .associatedTerminalPaneID),
                viewPosition: try? container.decode(IssueViewPosition.self, forKey: .issueViewPosition)
            )
            return
        }
        if container.contains(.pullRequestIdentity) || kind == .pullRequest {
            let identity = try container.decode(PullRequestIdentity.self, forKey: .pullRequestIdentity)
            self.init(
                id: try container.decode(UUID.self, forKey: .id),
                identity: identity,
                associatedTerminalPaneID: try container.decodeIfPresent(TerminalPane.ID.self, forKey: .associatedTerminalPaneID),
                viewState: (try? container.decode(PullRequestViewState.self, forKey: .pullRequestViewState)) ?? .init()
            )
            return
        }
        let schemaVersion =
            (decoder.userInfo[.snapshotSchemaVersion] as? Int)
            ?? SessionSnapshot.assumedLegacyVersionWhenAbsent
        let containsTypedIdentity = container.contains(.remoteResourceIdentity)
        let containsLegacyOrigin = container.contains(.remoteSnapshotOrigin)
        let hasTypedIdentity =
            try containsTypedIdentity
            && !container.decodeNil(forKey: .remoteResourceIdentity)
        let hasLegacyOrigin =
            try containsLegacyOrigin
            && !container.decodeNil(forKey: .remoteSnapshotOrigin)

        if schemaVersion >= 7, containsLegacyOrigin {
            throw DecodingError.dataCorruptedError(
                forKey: .remoteSnapshotOrigin,
                in: container,
                debugDescription: "Schema-v7 document panes cannot contain legacy remote provenance."
            )
        }
        if schemaVersion >= 7, containsTypedIdentity, !hasTypedIdentity {
            throw DecodingError.dataCorruptedError(
                forKey: .remoteResourceIdentity,
                in: container,
                debugDescription: "A present remote resource identity cannot be null."
            )
        }
        if hasTypedIdentity, hasLegacyOrigin {
            throw DecodingError.dataCorruptedError(
                forKey: .remoteResourceIdentity,
                in: container,
                debugDescription: "A document pane cannot contain both typed and legacy remote provenance."
            )
        }

        let identity: ResourceIdentity?
        if hasTypedIdentity {
            identity = try container.decode(ResourceIdentity.self, forKey: .remoteResourceIdentity)
        } else if hasLegacyOrigin {
            let origin = try container.decode(String.self, forKey: .remoteSnapshotOrigin)
            identity = try Self.migrateLegacyRemoteOrigin(origin, in: container)
        } else {
            identity = nil
        }

        if let identity, !identity.isSupportedRemoteMarkdownSnapshot {
            throw DecodingError.dataCorruptedError(
                forKey: .remoteResourceIdentity,
                in: container,
                debugDescription: "A remote document requires a valid remote Markdown identity."
            )
        }

        let transcriptIdentity = Self.decodeTolerantTranscriptIdentity(from: container)
        let branchChangesIdentity = Self.decodeTolerantBranchChangesIdentity(from: container)
        let generatedDocumentKind = Self.decodeGeneratedDocumentKind(
            from: container,
            transcriptIdentity: transcriptIdentity,
            branchChangesIdentity: branchChangesIdentity
        )

        self.init(
            id: try container.decode(UUID.self, forKey: .id),
            fileURL: try container.decode(URL.self, forKey: .fileURL),
            title: try container.decode(String.self, forKey: .title),
            associatedTerminalPaneID: try container.decodeIfPresent(
                TerminalPane.ID.self,
                forKey: .associatedTerminalPaneID
            ),
            remoteResourceIdentity: identity,
            remoteReadPolicy: container.contains(.remoteReadPolicy)
                ? ((try? container.decode(RemoteDocumentReadPolicy.self, forKey: .remoteReadPolicy))
                    ?? .confirmationRequired)
                : .declaredIdentity,
            agentTranscriptIdentity: transcriptIdentity,
            branchChangesIdentity: branchChangesIdentity,
            generatedDocumentKind: generatedDocumentKind
        )
    }

    /// Decodes transcript provenance leniently: an identity written by a newer
    /// build (an `AgentKind` this one has no case for) or a corrupted one drops
    /// the typed field rather than throwing. `generatedDocumentKind` retains
    /// ownership independently, so the restored tab remains read-only.
    private static func decodeTolerantTranscriptIdentity(
        from container: KeyedDecodingContainer<CodingKeys>
    ) -> AgentTranscriptIdentity? {
        // `(try? …) ?? nil` flattens the `AgentTranscriptIdentity??` that
        // `try?` wraps around an optional-returning decode. Load-bearing.
        (try? container.decodeIfPresent(
            AgentTranscriptIdentity.self,
            forKey: .agentTranscriptIdentity
        )) ?? nil
    }

    /// Same tolerance as `decodeTolerantTranscriptIdentity`: a newer or corrupt
    /// typed identity drops without dropping the tab, while the independent
    /// generated-document marker keeps it read-only.
    private static func decodeTolerantBranchChangesIdentity(
        from container: KeyedDecodingContainer<CodingKeys>
    ) -> BranchChangesIdentity? {
        // `(try? …) ?? nil` flattens the double optional `try?` wraps around an
        // optional-returning decode. Load-bearing.
        (try? container.decodeIfPresent(
            BranchChangesIdentity.self,
            forKey: .branchChangesIdentity
        )) ?? nil
    }

    private static func decodeGeneratedDocumentKind(
        from container: KeyedDecodingContainer<CodingKeys>,
        transcriptIdentity: AgentTranscriptIdentity?,
        branchChangesIdentity: BranchChangesIdentity?
    ) -> GeneratedDocumentKind? {
        if transcriptIdentity != nil { return .agentTranscript }
        if branchChangesIdentity != nil { return .branchChanges }
        if container.contains(.generatedDocumentKind) {
            return
                (try? container.decodeIfPresent(
                    GeneratedDocumentKind.self,
                    forKey: .generatedDocumentKind
                )) ?? .unknown
        }

        let declaredTranscript = container.contains(.agentTranscriptIdentity)
        let declaredBranchChanges = container.contains(.branchChangesIdentity)
        switch (declaredTranscript, declaredBranchChanges) {
        case (true, false): return .agentTranscript
        case (false, true): return .branchChanges
        case (true, true): return .unknown
        case (false, false): return nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        if let remoteResourceIdentity,
            !remoteResourceIdentity.isSupportedRemoteMarkdownSnapshot
        {
            throw EncodingError.invalidValue(
                remoteResourceIdentity,
                EncodingError.Context(
                    codingPath: encoder.codingPath,
                    debugDescription: "A remote document requires a valid remote Markdown identity."
                )
            )
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        // Keep a safe provider URL and neutral title for older decoders.
        try container.encode(issueIdentity?.webURL ?? pullRequestIdentity?.webURL ?? fileURL, forKey: .fileURL)
        try container.encode(issueIdentity?.tabTitle ?? pullRequestIdentity?.tabTitle ?? title, forKey: .title)
        try container.encodeIfPresent(associatedTerminalPaneID, forKey: .associatedTerminalPaneID)
        if let issueIdentity {
            try container.encode(GeneratedDocumentKind.githubIssue, forKey: .generatedDocumentKind)
            try container.encode(issueIdentity, forKey: .issueIdentity)
            try container.encodeIfPresent(issueViewPosition, forKey: .issueViewPosition)
            return
        }
        if let pullRequestIdentity {
            try container.encode(.pullRequest as GeneratedDocumentKind, forKey: .generatedDocumentKind)
            try container.encode(pullRequestIdentity, forKey: .pullRequestIdentity)
            try container.encodeIfPresent(pullRequestViewState, forKey: .pullRequestViewState)
            return
        }
        try container.encodeIfPresent(remoteResourceIdentity, forKey: .remoteResourceIdentity)
        try container.encode(remoteReadPolicy, forKey: .remoteReadPolicy)
        // No validity guard, unlike `remoteResourceIdentity`: an
        // `AgentTranscriptIdentity` cannot be constructed or decoded invalid,
        // and it has no mutable members to invalidate afterwards.
        try container.encodeIfPresent(agentTranscriptIdentity, forKey: .agentTranscriptIdentity)
        // No validity guard, for the same reason as the transcript identity: a
        // `BranchChangesIdentity` cannot be constructed or decoded invalid, and
        // it has no mutable members to invalidate afterwards.
        try container.encodeIfPresent(branchChangesIdentity, forKey: .branchChangesIdentity)
        try container.encodeIfPresent(generatedDocumentKind, forKey: .generatedDocumentKind)
    }

    private static func migrateLegacyRemoteOrigin(
        _ origin: String,
        in container: KeyedDecodingContainer<CodingKeys>
    ) throws -> ResourceIdentity {
        let match = [":~/", ":/"]
            .compactMap { separator in origin.range(of: separator).map { (separator, $0) } }
            .min { $0.1.lowerBound < $1.1.lowerBound }
        guard let match else {
            throw DecodingError.dataCorruptedError(
                forKey: .remoteSnapshotOrigin,
                in: container,
                debugDescription: "Legacy remote snapshot origin is malformed or ambiguous."
            )
        }
        let targetText = String(origin[..<match.1.lowerBound])
        let pathStart = origin.index(after: match.1.lowerBound)
        let path = String(origin[pathStart...])
        guard let target = RemoteTarget(parsing: targetText) else {
            throw DecodingError.dataCorruptedError(
                forKey: .remoteSnapshotOrigin,
                in: container,
                debugDescription: "Legacy remote snapshot origin has no valid SSH target."
            )
        }
        let identity = ResourceIdentity(
            location: .remote(target),
            path: ResourcePath(rawValue: path)
        )
        guard identity.isSupportedRemoteMarkdownSnapshot else {
            throw DecodingError.dataCorruptedError(
                forKey: .remoteSnapshotOrigin,
                in: container,
                debugDescription: "Legacy remote snapshot origin has no valid Markdown path."
            )
        }
        return identity
    }
}

public enum DocumentPaneAssociationPolicy: Sendable, Equatable {
    /// Capture the session's active terminal when the caller has no target.
    case captureActivePaneWhenNil
    /// Store nil when the caller has no safe target.
    case preserveNil
}

/// An entry in the workspace tab group.
public enum PaneTab: Identifiable, Hashable, Sendable {
    case document(DocumentPane)
    case terminal(TerminalPane)

    public var id: UUID {
        switch self {
        case let .document(document): document.id
        case let .terminal(pane): pane.id
        }
    }

    public var document: DocumentPane? {
        if case let .document(document) = self { return document }
        return nil
    }

    public var terminal: TerminalPane? {
        if case let .terminal(pane) = self { return pane }
        return nil
    }
}

extension PaneTab: Codable {
    private enum CodingKeys: String, CodingKey { case terminal }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.terminal) {
            guard (decoder.userInfo[.snapshotSchemaVersion] as? Int ?? 0) >= 8 else {
                throw DecodingError.dataCorruptedError(
                    forKey: .terminal, in: container,
                    debugDescription: "Terminal tabs require snapshot schema v8"
                )
            }
            let pane = try container.decode(TerminalPane.self, forKey: .terminal)
            guard pane.hasExplicitExecutionPlan else {
                throw DecodingError.dataCorruptedError(
                    forKey: .terminal, in: container,
                    debugDescription: "Terminal tab lacks an execution plan"
                )
            }
            self = .terminal(pane)
        } else {
            self = .document(try DocumentPane(from: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case let .document(document):
            try document.encode(to: encoder)
        case let .terminal(pane):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(pane, forKey: .terminal)
        }
    }
}

public struct DocumentGroup: Identifiable, Hashable, Sendable {
    public struct Companion: Codable, Hashable, Sendable {
        public var tabID: UUID
        public var anchorPaneID: TerminalPane.ID
        public var firstFraction: Double
    }

    public internal(set) var companion: Companion?
    public var companionTab: PaneTab? { entries.first { $0.id == companion?.tabID } }
    public var stripEntries: [PaneTab] { entries.filter { $0.id != companion?.tabID } }

    public var tabToShowSideBySide: PaneTab? {
        guard companion == nil, entries.count >= 2 else { return nil }
        let selected = entries.first { $0.id == selectedTabID }
        if selected?.terminal?.isBrowser == true {
            return entries.first { $0.document?.issueIdentity != nil }
                ?? entries.first { $0.id != selectedTabID }
        }
        return selected
    }

    mutating func normalizeCompanion(anchorExists: Bool = true) {
        if let companion,
            !anchorExists || entries.count < 2 || companionTab == nil
                || !TerminalSplit.fractionRange.contains(companion.firstFraction)
        {
            self.companion = nil
        }
        if selectedTabID == companion?.tabID || !entries.contains(where: { $0.id == selectedTabID }) {
            selectedTabID = entries.first(where: { $0.id != companion?.tabID })?.id
        }
    }

    func reidentified(id: UUID, entries: [PaneTab]) -> Self {
        let selectedIndex = self.entries.firstIndex { $0.id == selectedTabID } ?? 0
        var group = Self(id: id, entries: entries, selectedTabID: entries[selectedIndex].id)
        if var companion, let index = self.entries.firstIndex(where: { $0.id == companion.tabID }) {
            companion.tabID = entries[index].id
            group.companion = companion
        }
        return group
    }

    public let id: UUID
    public internal(set) var entries: [PaneTab]

    public var tabs: [DocumentPane] { entries.compactMap(\.document) }
    public var selectedTabID: DocumentPane.ID?
    /// Runtime-only terminal association for an empty Files browser.
    public var browserSourcePaneID: TerminalPane.ID?

    public init(id: UUID = UUID(), tabs: [DocumentPane], selectedTabID: DocumentPane.ID) {
        self.init(id: id, entries: tabs.map(PaneTab.document), selectedTabID: selectedTabID)
    }

    public init(id: UUID = UUID(), entries: [PaneTab], selectedTabID: UUID) {
        precondition(!entries.isEmpty, "DocumentGroup must contain at least one tab")
        self.id = id
        self.entries = entries
        self.selectedTabID = entries.contains { $0.id == selectedTabID } ? selectedTabID : entries[0].id
        browserSourcePaneID = nil
    }

    public var selectedTerminal: TerminalPane? {
        entries.first(where: { $0.id == selectedTabID })?.terminal
    }

    mutating func replaceEntry(at index: Int, with replacement: PaneTab) {
        if entries[index].id == selectedTabID {
            selectedTabID = replacement.id
        }
        if companion?.tabID == entries[index].id {
            companion?.tabID = replacement.id
        }
        entries[index] = replacement
    }

    mutating func removeEntry(at index: Int) {
        let removed = entries.remove(at: index)
        if removed.id == selectedTabID {
            let stripIndex = entries.prefix(index).filter { $0.id != companion?.tabID }.count
            let remaining = stripEntries
            selectedTabID = remaining.isEmpty ? nil : remaining[min(stripIndex, remaining.count - 1)].id
        }
        normalizeCompanion()
    }

    mutating func mapDocuments(_ transform: (DocumentPane) -> DocumentPane) {
        for index in entries.indices {
            if let document = entries[index].document {
                replaceEntry(at: index, with: .document(transform(document)))
            }
        }
    }

    public init(id: UUID = UUID(), browsingFrom paneID: TerminalPane.ID) {
        self.id = id
        entries = []
        selectedTabID = nil
        browserSourcePaneID = paneID
    }

    public var isBrowserOnly: Bool {
        entries.isEmpty
    }

    public var selectedTab: DocumentPane? {
        entries.first(where: { $0.id == selectedTabID })?.document
    }

    public func tab(id: DocumentPane.ID) -> DocumentPane? {
        entries.first(where: { $0.id == id })?.document
    }

    public func tab(forNormalizedURL normalizedURL: URL) -> DocumentPane? {
        tabs.first(where: {
            $0.remoteResourceIdentity == nil && $0.pullRequestIdentity == nil && $0.issueIdentity == nil
                && $0.fileURL.standardizedFileURL == normalizedURL
        })
    }

    public func tab(forRemoteResource identity: ResourceIdentity) -> DocumentPane? {
        tabs.first(where: { $0.remoteResourceIdentity == identity })
    }

    /// Returns nil when there is no other tab to select.
    public func adjacentTabID(offset: Int) -> DocumentPane.ID? {
        let entries = stripEntries
        guard entries.count > 1,
            let index = entries.firstIndex(where: { $0.id == selectedTabID })
        else {
            return nil
        }
        let count = entries.count
        return entries[((index + offset) % count + count) % count].id
    }
}

extension DocumentGroup: Codable {
    static let emptyAfterRecoveryDescription =
        "DocumentGroup has no valid tabs after dropping malformed entries"

    private enum CodingKeys: String, CodingKey {
        case id
        case tabs
        case selectedTabID
        case companion
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        var tabsContainer = try container.nestedUnkeyedContainer(forKey: .tabs)
        var entries: [PaneTab] = []
        while !tabsContainer.isAtEnd {
            let tabDecoder = try tabsContainer.superDecoder()
            do {
                entries.append(try PaneTab(from: tabDecoder))
            } catch {
                (decoder.userInfo[.snapshotDecodeRecoveryRecorder]
                    as? SessionSnapshotDecodeRecoveryRecorder)?.recordDroppedDocumentTab()
            }
        }
        // Keep decode catchable: empty groups are invalid, while a stale
        // selectedTabID is disposable UI state and clamps in init.
        guard !entries.isEmpty else {
            throw EmptyDocumentGroupDecodingError()
        }
        self.init(
            id: try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID(),
            entries: entries,
            selectedTabID: (try? container.decode(UUID.self, forKey: .selectedTabID))
                ?? entries[0].id
        )
        companion = try? container.decode(Companion.self, forKey: .companion)
        normalizeCompanion()
    }

    public func encode(to encoder: Encoder) throws {
        guard !entries.isEmpty else {
            throw EncodingError.invalidValue(
                self,
                EncodingError.Context(
                    codingPath: encoder.codingPath,
                    debugDescription: "Browser-only DocumentGroup values are runtime-only"
                )
            )
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(entries, forKey: .tabs)
        try container.encodeIfPresent(selectedTabID, forKey: .selectedTabID)
        try container.encodeIfPresent(companion, forKey: .companion)
    }
}

struct EmptyDocumentGroupDecodingError: Error {}
