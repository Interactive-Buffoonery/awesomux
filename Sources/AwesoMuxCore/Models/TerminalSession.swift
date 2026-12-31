import AwesoMuxBridgeProtocol
import Foundation

public struct TerminalSession: Identifiable, Hashable, Sendable {
    public let id: UUID
    private var storedTitle: String
    public private(set) var syntheticTitle: SyntheticSessionTitle?
    public var title: String {
        get { displayTitle() }
        set {
            storedTitle = newValue
            syntheticTitle = nil
        }
    }

    public func displayTitle(
        bundle: Bundle = .main,
        locale: Locale = .current
    ) -> String {
        syntheticTitle?.localizedTitle(bundle: bundle, locale: locale) ?? storedTitle
    }

    /// What `displayTitle(bundle:locale:)` would produce if the raw title were
    /// `rawTitleOverride`: the synthetic-title localization path still wins
    /// (a synthetic title ignores `storedTitle` by definition), otherwise the
    /// override passes through verbatim.
    ///
    /// For surfaces that must name this session by a title snapshot that did
    /// not come from storage — the sidebar's coarse-mirror map, where the
    /// stored value can be a fresher string than the row is showing (issue
    /// #327). The override is non-optional because an empty coarse title is a
    /// valid snapshot, not evidence that no snapshot exists.
    public func displayTitle(
        bundle: Bundle = .main,
        locale: Locale = .current,
        overridingRawTitle rawTitleOverride: String
    ) -> String {
        syntheticTitle?.localizedTitle(bundle: bundle, locale: locale)
            ?? rawTitleOverride
    }
    public var workingDirectory: String
    public var isTitleUserEdited: Bool
    public internal(set) var emoji: String?
    /// Per-workspace notification mute. Gates only the interruptive
    /// channels (macOS banner + sound) — the workspace keeps its sidebar
    /// indicators, unread badges, and dock-badge contribution so state stays
    /// visible. Local-machine state: persisted in the session snapshot and
    /// discarded with the workspace.
    public var notificationsMuted: Bool
    public var moveOrigin: PaneMoveOrigin?
    public var layout: TerminalPaneLayout {
        didSet { layout = layout.normalizingCompanion() }
    }
    public var activePaneID: TerminalPane.ID

    public init(
        id: UUID = UUID(),
        title: String,
        workingDirectory: String,
        syntheticTitle: SyntheticSessionTitle? = nil,
        isTitleUserEdited: Bool = false,
        emoji: String? = nil,
        notificationsMuted: Bool = false,
        moveOrigin: PaneMoveOrigin? = nil,
        agentKind: AgentKind? = nil,
        agentState: AgentState? = nil,
        agentExecutionState: AgentExecutionState? = nil,
        attentionReason: AttentionReason? = nil,
        lastAgentStateChangeAt: Date? = nil,
        needsTerminalQuitConfirmation: Bool = false,
        shellActivity: ShellActivity = .idle,
        unreadNotificationCount: Int = 0,
        layout: TerminalPaneLayout? = nil,
        activePaneID: TerminalPane.ID? = nil,
        executionPlan: PaneExecutionPlan = .local
    ) {
        let legacy = LegacyState(
            agentKind: agentKind,
            agentState: agentState,
            agentExecutionState: agentExecutionState,
            attentionReason: attentionReason,
            lastAgentStateChangeAt: lastAgentStateChangeAt,
            needsTerminalQuitConfirmation: needsTerminalQuitConfirmation,
            shellActivity: shellActivity,
            unreadNotificationCount: unreadNotificationCount
        )
        var resolvedLayout =
            layout
            ?? legacy.initialLayout(
                title: syntheticTitle?.localizedTitle() ?? title,
                workingDirectory: workingDirectory,
                executionPlan: executionPlan
            )

        // A session layout must contain at least one terminal pane. A document-only
        // layout is structurally invalid: sessions always root at a terminal, with
        // documents as auxiliary leaves. Fail loudly at construction so the bad
        // layout is caught at the call site rather than silently producing a session
        // with no active pane. Only the reducer should construct sessions with
        // non-trivial layouts, and it never builds doc-only roots.
        precondition(
            resolvedLayout.firstWorkspaceTerminal != nil,
            "TerminalSession layout must contain at least one terminal pane; "
                + "documents are auxiliary and cannot be a layout root"
        )

        resolvedLayout = resolvedLayout.normalizingCompanion()
        let resolvedActivePaneID: TerminalPane.ID
        if let activePaneID, resolvedLayout.visiblePaneIDs.contains(activePaneID) {
            resolvedActivePaneID = activePaneID
        } else {
            resolvedActivePaneID = resolvedLayout.firstPaneID
        }

        // Legacy callers can supply session-level state alongside a layout.
        // Fold it into the active pane without disturbing siblings. Passing
        // nil for `agentKind` preserves the kind already stored on the pane.
        if layout != nil, legacy.hasSessionLevelAgentParams {
            resolvedLayout = resolvedLayout.mappingPanes { pane in
                guard pane.id == resolvedActivePaneID else { return pane }
                return legacy.applying(to: pane)
            }
        }

        self.id = id
        let acceptedSyntheticTitle = isTitleUserEdited ? nil : syntheticTitle
        self.storedTitle = acceptedSyntheticTitle?.canonicalTitle ?? title
        self.syntheticTitle = acceptedSyntheticTitle
        self.workingDirectory = workingDirectory
        self.isTitleUserEdited = isTitleUserEdited
        self.emoji = WorkspaceEmoji.validated(emoji)
        self.notificationsMuted = notificationsMuted
        self.moveOrigin = moveOrigin
        self.layout = resolvedLayout
        self.activePaneID = resolvedActivePaneID
    }
}

extension TerminalSession: Codable {
    // The four session-level agent keys are decode-only. Keep explicit v1
    // attention for the restore reducer to evaluate, but discard unread
    // badges. New snapshots store agent state on each pane.
    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case syntheticTitle
        case workingDirectory
        case isTitleUserEdited
        case emoji
        case notificationsMuted
        case moveOrigin
        case agentKind
        case agentExecutionState
        case attentionReason
        case agentState
        case layout
        case activePaneID
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let (layout, schemaVersion) = try Self.decodedLayout(from: container, decoder: decoder)
        let foldsLegacyAgentState = schemaVersion < 2
        func legacyValue<Value: Decodable>(_ key: CodingKeys, as type: Value.Type) throws -> Value? {
            foldsLegacyAgentState ? try container.decodeIfPresent(type, forKey: key) : nil
        }
        let legacyAgentState = try legacyValue(.agentState, as: AgentState.self)
        let rawTitle = try container.decode(String.self, forKey: .title)
        let isTitleUserEdited =
            try container.decodeIfPresent(
                Bool.self,
                forKey: .isTitleUserEdited
            ) ?? false
        let activePaneID = try container.decodeIfPresent(UUID.self, forKey: .activePaneID)
        let decodedAgentKind = try legacyValue(.agentKind, as: AgentKind.self)
        let syntheticTitle = try Self.decodedSyntheticTitle(
            from: container, schemaVersion: schemaVersion, rawTitle: rawTitle, isTitleUserEdited: isTitleUserEdited,
            activeAgentKind: activePaneID.flatMap { layout?.pane(id: $0)?.agentKind }
                ?? layout?.firstPane?.agentKind ?? decodedAgentKind ?? .shell
        )
        self.init(
            id: try container.decode(UUID.self, forKey: .id),
            title: rawTitle,
            workingDirectory: try container.decode(String.self, forKey: .workingDirectory),
            syntheticTitle: syntheticTitle,
            isTitleUserEdited: isTitleUserEdited,
            emoji: (try? container.decodeIfPresent(String.self, forKey: .emoji)) ?? nil,
            // Older snapshots omit this key, as do current ones when false.
            notificationsMuted: try container.decodeIfPresent(
                Bool.self,
                forKey: .notificationsMuted
            ) ?? false,
            // Like tolerant pane-color decoding, a forward-written or corrupt
            // additive value must not quarantine the whole session snapshot.
            moveOrigin: (try? container.decodeIfPresent(PaneMoveOrigin.self, forKey: .moveOrigin))
                ?? nil,
            agentKind: decodedAgentKind,
            agentState: legacyAgentState,
            agentExecutionState: try legacyValue(.agentExecutionState, as: AgentExecutionState.self),
            attentionReason: try legacyValue(.attentionReason, as: AttentionReason.self),
            layout: layout,
            activePaneID: activePaneID
        )

        if layout == nil { markSynthesizedPlanImplicit() }
    }

    private mutating func markSynthesizedPlanImplicit() {
        // A true v1 session has no layout key. The memberwise initializer must
        // synthesize a pane for it, but that pane's default local plan is not
        // persisted evidence: restore still needs to inherit the group's
        // legacy remote target.
        if var synthesizedPane = activePane {
            synthesizedPane.hasExplicitExecutionPlan = false
            self.layout =
                self.layout.replacingPane(
                    id: synthesizedPane.id,
                    with: .pane(synthesizedPane)
                ) ?? self.layout
        }
    }

    private static func decodedLayout(
        from container: KeyedDecodingContainer<CodingKeys>, decoder: Decoder
    ) throws -> (layout: TerminalPaneLayout?, schemaVersion: Int) {
        var layout = try container.decodeIfPresent(TerminalPaneLayout.self, forKey: .layout)

        // Reject document-only layouts before the initializer traps on a
        // missing terminal. Persistence can quarantine a decoding error.
        if let layout, layout.firstWorkspaceTerminal == nil {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "TerminalSession layout has no terminal pane; document-only layouts are invalid"
                )
            )
        }

        // Keep each migration tied to its introduction version. Comparing
        // with the current schema would replay it on every subsequent bump.
        // From v2 on, per-pane state wins even if stale session keys remain.
        // A bare decode has no snapshot envelope and defaults to v1.
        let schemaVersion =
            (decoder.userInfo[.snapshotSchemaVersion] as? Int)
            ?? SessionSnapshot.assumedLegacyVersionWhenAbsent

        // Backfill missing terminal associations only before v5. In newer
        // snapshots nil has its own live-send recovery rules, and an explicit
        // dangling association must still fail closed.
        if schemaVersion < 5, let decoded = layout {
            layout = DocumentGroupMigration.migratingLegacyDocumentLeaves(in: decoded)
        }

        return (layout, schemaVersion)
    }

    private static func decodedSyntheticTitle(
        from container: KeyedDecodingContainer<CodingKeys>, schemaVersion: Int, rawTitle: String,
        isTitleUserEdited: Bool, activeAgentKind: AgentKind
    ) throws -> SyntheticSessionTitle? {
        let syntheticTitle: SyntheticSessionTitle?
        if schemaVersion < 6 {
            syntheticTitle =
                isTitleUserEdited
                ? nil
                : SyntheticSessionTitle.inferred(
                    from: rawTitle,
                    preferredAgentKind: activeAgentKind
                )
        } else {
            syntheticTitle = try container.decodeIfPresent(
                SyntheticSessionTitle.self,
                forKey: .syntheticTitle
            )
        }

        return syntheticTitle
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(storedTitle, forKey: .title)
        try container.encodeIfPresent(syntheticTitle, forKey: .syntheticTitle)
        try container.encode(workingDirectory, forKey: .workingDirectory)
        try container.encode(isTitleUserEdited, forKey: .isTitleUserEdited)
        try container.encodeIfPresent(emoji, forKey: .emoji)
        // Omit when false so snapshots for users who never mute stay
        // byte-for-byte unchanged (same rationale as `recentlyClosed`).
        if notificationsMuted {
            try container.encode(notificationsMuted, forKey: .notificationsMuted)
        }
        if let moveOrigin {
            try container.encode(moveOrigin, forKey: .moveOrigin)
        }
        try container.encode(layout, forKey: .layout)
        try container.encode(activePaneID, forKey: .activePaneID)
    }
}
