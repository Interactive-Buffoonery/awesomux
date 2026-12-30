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
        var resolvedLayout: TerminalPaneLayout
        if let layout {
            resolvedLayout = layout
        } else {
            resolvedLayout = .pane(
                TerminalPane(
                    title: syntheticTitle?.localizedTitle() ?? title,
                    workingDirectory: workingDirectory,
                    agentKind: agentKind ?? .shell,
                    // Session-level kinds are persisted state (see the legacy fold
                    // below), so they keep the strict cross-kind guard.
                    agentKindIsRuntimeEstablished: agentKind != nil,
                    agentState: agentState,
                    agentExecutionState: agentExecutionState,
                    attentionReason: attentionReason,
                    lastAgentStateChangeAt: lastAgentStateChangeAt ?? Date(),
                    shellActivity: shellActivity,
                    needsTerminalQuitConfirmation: needsTerminalQuitConfirmation,
                    unreadNotificationCount: unreadNotificationCount,
                    executionPlan: executionPlan
                ))
        }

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
        if layout != nil,
            Self.hasSessionLevelAgentParams(
                agentKind: agentKind,
                agentState: agentState,
                agentExecutionState: agentExecutionState,
                attentionReason: attentionReason,
                needsTerminalQuitConfirmation: needsTerminalQuitConfirmation,
                shellActivity: shellActivity,
                unreadNotificationCount: unreadNotificationCount
            )
        {
            resolvedLayout = resolvedLayout.mappingPanes { pane in
                guard pane.id == resolvedActivePaneID else { return pane }
                var folded = pane
                if let agentKind {
                    folded.agentKind = agentKind
                    // Legacy session-level kinds are persisted state, never a
                    // live viewport guess, so they keep the strict cross-kind
                    // guard (nested child processes must not take the pane
                    // over). Only `applyDetectedAgentState`'s text claims are
                    // reclaimable.
                    folded.agentKindIsRuntimeEstablished = true
                }
                if let agentExecutionState {
                    folded.agentExecutionState = agentExecutionState
                } else if let executionState = agentState?.executionState {
                    folded.agentExecutionState = executionState
                }
                // Only explicit attention survives migration. Deriving it from
                // the old display state could resurrect a stale prompt.
                if let attentionReason {
                    folded.attentionReason = attentionReason
                }
                if let lastAgentStateChangeAt {
                    folded.lastAgentStateChangeAt = lastAgentStateChangeAt
                }
                // Only overwrite the runtime/badge fields when the caller set a
                // non-default value. The Codable decode path always leaves these
                // at their defaults, so an unconditional write would zero the
                // active pane's OWN decoded unread/activity whenever a stray
                // legacy session key triggered the fold (M3).
                if shellActivity != .idle {
                    folded.shellActivity = shellActivity
                }
                if needsTerminalQuitConfirmation {
                    folded.needsTerminalQuitConfirmation = needsTerminalQuitConfirmation
                }
                if unreadNotificationCount != 0 {
                    folded.unreadNotificationCount = unreadNotificationCount
                }
                return folded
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

    private static func hasSessionLevelAgentParams(
        agentKind: AgentKind?,
        agentState: AgentState?,
        agentExecutionState: AgentExecutionState?,
        attentionReason: AttentionReason?,
        needsTerminalQuitConfirmation: Bool,
        shellActivity: ShellActivity,
        unreadNotificationCount: Int
    ) -> Bool {
        agentKind != nil
            || agentState != nil
            || agentExecutionState != nil
            || attentionReason != nil
            || needsTerminalQuitConfirmation
            || shellActivity != .idle
            || unreadNotificationCount != 0
    }
}

public extension TerminalSession {
    var activePane: TerminalPane? {
        layout.pane(id: activePaneID) ?? layout.firstPane
    }

    /// Every pane in tree order. Source of all session-level rollups; collected
    /// in a single O(panes) tree walk.
    var panes: [TerminalPane] {
        var panes: [TerminalPane] = []
        layout.appendPanes(into: &panes)
        return panes
    }

    /// Visits each pane in tree order without allocating the `panes` array —
    /// for hot read-only loops (shell-activity refresh, notification eval).
    func forEachPane(_ body: (TerminalPane) -> Void) {
        layout.forEachPane(body)
    }

    /// The sidebar glyph follows the pane with the highest-priority
    /// state, which can differ from the active pane.
    func agentRollup() -> SessionAgentRollup {
        var snapshots: [PaneAgentSnapshot] = []
        forEachPane { snapshots.append($0.agentSnapshot()) }
        return SessionAgentRollup.from(snapshots)
            ?? SessionAgentRollup(
                state: .idle,
                winningPaneID: activePaneID,
                winningAgentKind: .shell,
                unreadTotal: 0
            )
    }

    /// Highest-priority raw agent state. A shell command can report
    /// `.running` here while `effectiveChromeState` reports idle.
    var agentState: AgentState {
        panes.map(\.agentState).min { $0.priority < $1.priority } ?? .idle
    }

    /// Loudest pane's chrome-collapsed display state — what the sidebar badge
    /// shows (shell panes read idle/running keyed on debounced activity).
    var effectiveChromeState: AgentState {
        agentRollup().state
    }

    /// The active pane's kind — for the few genuinely active-pane reads (path
    /// bar, shell-feature gating). Attention/state display follows the rollup's
    /// `winningAgentKind`, NOT this.
    var activeAgentKind: AgentKind {
        activePane?.agentKind ?? .shell
    }

    var needsAcknowledgement: Bool {
        // Mirrors `needsUserInput`: walks the layout so no pane array is
        // allocated. Read per store commit and per body eval, but still not a
        // measurable win — consistency with its sibling is the point.
        layout.contains { $0.attentionReason != nil }
    }

    /// Blocking reasons that require a human answer, unlike generic attention
    /// from a bell, desktop notification, or background output. Sidebar promotion
    /// also includes those generic cues; input safety and passive acknowledgement
    /// still use this narrower gate. These are the same two reasons
    /// `SessionRestoreReducer` keeps across a relaunch.
    ///
    /// Session-wide by design: a split workspace stays lifted while ANY pane is
    /// still waiting, even though the selection dwell acknowledges only the
    /// active pane.
    var needsUserInput: Bool {
        // Walks the layout instead of `panes` — reconcile reads this for every
        // session on every commit, and `panes` materializes an array per call.
        layout.contains { $0.attentionReason?.awaitsExplicitAnswer == true }
    }

    /// Whether any pane's finished turn has been reported unanswered — the
    /// second Needs Input membership source, held in `SessionStore` rather than
    /// on the pane because it is runtime-only state, not part of the workspace.
    ///
    /// Session-wide for the same reason as `needsUserInput`: a split workspace
    /// stays lifted while ANY pane is still waiting on the user.
    func hasUnansweredTurn(in paneIDs: Set<TerminalPane.ID>) -> Bool {
        guard !paneIDs.isEmpty else { return false }
        return layout.contains { paneIDs.contains($0.id) }
    }

    /// Summed across panes for badge display. Flipped from a stored var to a
    /// computed rollup — every former write moved to the owning pane.
    var unreadNotificationCount: Int {
        panes.reduce(0) { $0 + $1.unreadNotificationCount }
    }

    /// Whether any pane would lose work if the app quit right now.
    func isQuitRisk(at now: Date = Date()) -> Bool {
        panes.contains { $0.isQuitRisk(at: now) }
    }

    /// Whether any pane would lose work if this session were CLOSED (destroyed,
    /// daemon session included) — see `TerminalPane.isCloseRisk`.
    func isCloseRisk(at now: Date = Date()) -> Bool {
        panes.contains { $0.isCloseRisk(at: now) }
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
        let foldsLegacyAgentState = schemaVersion < 2

        // Backfill missing terminal associations only before v5. In newer
        // snapshots nil has its own live-send recovery rules, and an explicit
        // dangling association must still fail closed.
        if schemaVersion < 5, let decoded = layout {
            layout = DocumentGroupMigration.migratingLegacyDocumentLeaves(in: decoded)
        }

        let legacyAgentState =
            foldsLegacyAgentState
            ? try container.decodeIfPresent(AgentState.self, forKey: .agentState)
            : nil

        let rawTitle = try container.decode(String.self, forKey: .title)
        let isTitleUserEdited =
            try container.decodeIfPresent(
                Bool.self,
                forKey: .isTitleUserEdited
            ) ?? false
        let activePaneID = try container.decodeIfPresent(UUID.self, forKey: .activePaneID)
        let decodedAgentKind =
            foldsLegacyAgentState
            ? try container.decodeIfPresent(AgentKind.self, forKey: .agentKind)
            : nil
        let activeAgentKind =
            activePaneID.flatMap { layout?.pane(id: $0)?.agentKind }
            ?? layout?.firstPane?.agentKind
            ?? decodedAgentKind
            ?? .shell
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
            agentExecutionState: foldsLegacyAgentState
                ? try container.decodeIfPresent(
                    AgentExecutionState.self,
                    forKey: .agentExecutionState
                )
                : nil,
            attentionReason: foldsLegacyAgentState
                ? try container.decodeIfPresent(
                    AttentionReason.self,
                    forKey: .attentionReason
                )
                : nil,
            layout: layout,
            activePaneID: activePaneID
        )

        // A true v1 session has no layout key. The memberwise initializer must
        // synthesize a pane for it, but that pane's default local plan is not
        // persisted evidence: restore still needs to inherit the group's
        // legacy remote target.
        if layout == nil, var synthesizedPane = activePane {
            synthesizedPane.hasExplicitExecutionPlan = false
            self.layout =
                self.layout.replacingPane(
                    id: synthesizedPane.id,
                    with: .pane(synthesizedPane)
                ) ?? self.layout
        }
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
