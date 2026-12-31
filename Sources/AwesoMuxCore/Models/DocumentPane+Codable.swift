import Foundation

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
        let identity = try Self.decodeRemoteIdentity(from: container, schemaVersion: schemaVersion)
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

    private static func decodeRemoteIdentity(
        from container: KeyedDecodingContainer<CodingKeys>, schemaVersion: Int
    ) throws -> ResourceIdentity? {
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
        return identity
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
