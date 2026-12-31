import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import Foundation
import UnicodeHygiene

enum PaletteCommandSelectionScope: Equatable {
    case none
    case workspace
    case pane
    case documentTab
}

@MainActor
struct PaletteCommand: Identifiable {
    let id: String
    let title: String
    let subtitle: String?
    let keywords: [String]
    let shortcut: KeyBinding?
    let isEnabled: Bool
    /// False when this command has no meaning in the current selection.
    /// Unlike temporary execution blockers, this removes its registry entry.
    let isContextuallyAvailable: Bool
    let selectionScope: PaletteCommandSelectionScope
    let run: @MainActor () -> Void

    init(
        id: String,
        title: String,
        subtitle: String?,
        keywords: [String],
        shortcut: KeyBinding?,
        isEnabled: Bool,
        isContextuallyAvailable: Bool = true,
        selectionScope: PaletteCommandSelectionScope,
        run: @escaping @MainActor () -> Void
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.keywords = keywords
        self.shortcut = shortcut
        self.isEnabled = isEnabled
        self.isContextuallyAvailable = isContextuallyAvailable
        self.selectionScope = selectionScope
        self.run = run
    }
}

extension PaletteCommand {
    static func agentSetupUUID(fromID id: String) -> UUID? {
        guard id.hasPrefix("agentSetup.") else { return nil }
        return UUID(uuidString: String(id.dropFirst("agentSetup.".count)))
    }

    static func agentSetup(
        _ setup: AgentSetup,
        position: Int,
        run: @escaping @MainActor () -> Void
    ) -> PaletteCommand {
        PaletteCommand(
            id: "agentSetup.\(setup.id)",
            title: String(
                format: String(localized: "Launch %@, setup %@", comment: "Launch setup name and list position"), setup.name,
                String(position)),
            subtitle: setup.provider.rawValue,
            keywords: ["agent", "launch", setup.provider.rawValue, setup.name],
            shortcut: nil,
            isEnabled: setup.enabled,
            selectionScope: .pane,
            run: run
        )
    }

    /// Pure factory for a user-defined custom command's palette entry, kept
    /// out of `AwesoMuxApp` so id/title/keyword wiring is unit-testable. The
    /// dot id separator matches the `daemonJump.` precedent. Deliberately
    /// never routed through `PaletteQuickRunDetector` — its `isShellyToken`
    /// heuristic silently rejects valid stored commands like `./script.sh`
    /// or `FOO=1 make`.
    static let customCommandIDPrefix = "customCommand."

    /// Inverse of the factory's id encoding, so the app's palette-miss path
    /// can recognize a custom command that was deleted after palette-open and
    /// route it to the store-backed feedback instead of failing silently.
    static func customCommandUUID(fromID id: PaletteCommand.ID) -> UUID? {
        guard id.hasPrefix(customCommandIDPrefix) else {
            return nil
        }
        return UUID(uuidString: String(id.dropFirst(customCommandIDPrefix.count)))
    }

    static func customCommand(
        _ customCommand: CustomCommand,
        selectionScope: PaletteCommandSelectionScope,
        run: @escaping @MainActor () -> Void
    ) -> PaletteCommand {
        PaletteCommand(
            id: "\(customCommandIDPrefix)\(customCommand.id.uuidString)",
            title: customCommand.name,
            subtitle: customCommand.command,
            keywords: ["custom", "command", "run", "shortcut", customCommand.command],
            shortcut: nil,
            isEnabled: true,
            selectionScope: selectionScope,
            run: run
        )
    }
}

@MainActor
enum PaletteCommandRegistry {
    static let reopenRecentIDPrefix = "reopenRecent."
    static let openRecentLinkIDPrefix = "openRecentLink."

    static func commands(
        sessionStore: SessionStore,
        availability: PaletteCommandAvailability,
        actions: PaletteAppActions,
        selectedWorkspaceTitle: String? = nil,
        keyboard: KeyboardConfig = .defaultValue
    ) -> [PaletteCommand] {
        let context = PaletteCommandContext(
            sessionStore: sessionStore, availability: availability, actions: actions, selectedWorkspaceTitle: selectedWorkspaceTitle)
        var commands: [PaletteCommand] = []
        commands.append(contentsOf: context.workspaceCreationCommands())
        commands.append(contentsOf: context.connectionsAndNamesCommands())
        commands.append(contentsOf: context.workspaceClosingCommands())
        commands.append(contentsOf: context.splitCommands())
        commands.append(contentsOf: context.paneLifecycleCommands())
        commands.append(contentsOf: context.searchCommands())
        commands.append(contentsOf: context.repositoryCommands())
        commands.append(contentsOf: context.remotePaneCommands())
        commands.append(contentsOf: context.paneNavigationCommands())
        commands.append(contentsOf: context.browserAndShellCommands())
        commands.append(contentsOf: context.documentNavigationCommands())
        commands.append(contentsOf: context.documentActionsCommands())
        commands.append(contentsOf: context.verticalMovesCommands())
        commands.append(contentsOf: context.horizontalMovesCommands())
        commands.append(contentsOf: context.paneTransfersCommands())
        commands.append(contentsOf: focusCommands(context))
        commands.append(contentsOf: context.agentAttentionCommands())
        commands.append(contentsOf: context.panelsCommands())
        commands.append(contentsOf: context.sidebarCommands())
        commands.append(contentsOf: jumpCommands(context))
        commands.append(contentsOf: context.workspaceNavigationCommands())
        commands.append(contentsOf: context.settingsCommands())
        commands.append(contentsOf: context.filesAndSessionsCommands())
        commands.append(contentsOf: context.layoutsCommands())
        commands.append(contentsOf: context.worktreesCommands())
        appendRecentCommands(to: &commands, sessionStore: sessionStore, actions: actions, selected: context.selected)
        return commands.filter(\.isContextuallyAvailable).map { command in
            guard let shortcut = command.shortcut.map({ KeyboardShortcutCatalog.resolved($0, keyboard: keyboard) }) else { return command }
            return PaletteCommand(
                id: command.id,
                title: command.title,
                subtitle: command.subtitle,
                keywords: command.keywords,
                shortcut: shortcut.isAssigned ? shortcut : nil,
                isEnabled: command.isEnabled,
                isContextuallyAvailable: command.isContextuallyAvailable,
                selectionScope: command.selectionScope,
                run: command.run
            )
        }
    }

    private static func focusCommands(_ context: PaletteCommandContext) -> [PaletteCommand] {
        let actions = context.actions
        let selectedPaneCount = context.selected?.layout.visiblePaneCount ?? 0
        return KeyboardShortcutCatalog.focusPaneBindings.enumerated().map { offset, binding in
            let paneIndex = offset + 1
            return PaletteCommand(
                id: binding.id,
                title: binding.action,
                subtitle: nil,
                keywords: ["pane", "terminal", "focus", "\(paneIndex)"],
                shortcut: binding,
                // Gate on the pane count alone, exactly as the Pane menu
                // does. A `> 1` guard here would disable "Focus Pane 1" in
                // a single-pane workspace while the menu row for the same
                // command is enabled.
                isEnabled: paneIndex <= selectedPaneCount,
                selectionScope: .workspace,
                run: { actions.focusPane(paneIndex) }
            )
        }
    }
    private static func jumpCommands(_ context: PaletteCommandContext) -> [PaletteCommand] {
        let actions = context.actions
        let availability = context.availability
        let workspaceCount = context.workspaceCount
        return KeyboardShortcutCatalog.jumpWorkspaces.enumerated().map { offset, binding in
            let workspaceIndex = offset + 1
            return PaletteCommand(
                id: binding.id,
                title: binding.action,
                subtitle: nil,
                keywords: ["workspace", "session", "jump", "\(workspaceIndex)"],
                shortcut: binding,
                isEnabled: !availability.isAnySheetPresented && offset < workspaceCount,
                selectionScope: .none,
                run: { actions.jumpWorkspace(offset) }
            )
        }
    }
    private static func appendRecentCommands(
        to commands: inout [PaletteCommand], sessionStore: SessionStore, actions: PaletteAppActions, selected: TerminalSession?
    ) {
        // One targeted-reopen command per recently-closed entry (INT-282) —
        // the palette twin of the Dock "Recent Workspaces" submenu. Dot id
        // matches the `daemonJump.` / `customCommand.` precedent; at most one
        // reopen entry per sessionID (drain before restore).
        commands.append(
            contentsOf: sessionStore.recentWorkspaces(
                limit: SessionStore.maxRecentlyClosed
            ).map { entry in
                PaletteCommand(
                    id: "\(reopenRecentIDPrefix)\(entry.sessionID.uuidString)",
                    title: "Reopen: \(DockRecentWorkspaceMenu.displayTitle(for: entry))",
                    // Relative close time so same-titled entries (two "scratch"
                    // workspaces) stay distinguishable in the list.
                    subtitle: "Closed \(entry.closedAt.formatted(.relative(presentation: .named)))",
                    keywords: ["restore", "recent", "reopen", "closed"],
                    shortcut: nil,
                    isEnabled: true,
                    selectionScope: .none,
                    run: { actions.reopenRecent(entry) }
                )
            })

        if let selected, let activePane = selected.activePane {
            let sessionID = selected.id
            let paneID = activePane.id
            commands.append(
                contentsOf: activePane.recentLinks.values.map { value in
                    let presentation = recentLinkPresentation(for: value)
                    return PaletteCommand(
                        id: "\(openRecentLinkIDPrefix)\(stableDigest(of: value, paneID: paneID))",
                        title: String(
                            localized: "Open Recent Link",
                            comment: "Command palette action for opening a link detected in a terminal pane"
                        ),
                        subtitle: presentation.preview,
                        keywords: ["link", "url", "open", "recent"] + presentation.keywords,
                        shortcut: nil,
                        isEnabled: true,
                        selectionScope: .pane,
                        run: { actions.openRecentLink(value, sessionID, paneID) }
                    )
                })
        }

    }
    static func command(id: PaletteCommand.ID, in commands: [PaletteCommand]) -> PaletteCommand? {
        commands.first { $0.id == id }
    }

    private static func stableDigest(of value: String, paneID: TerminalPane.ID) -> String {
        var digest: UInt64 = 14_695_981_039_346_656_037
        for byte in paneID.uuidString.utf8 {
            digest = (digest ^ UInt64(byte)) &* 1_099_511_628_211
        }
        digest = (digest ^ 0xFF) &* 1_099_511_628_211
        for byte in value.utf8 {
            digest = (digest ^ UInt64(byte)) &* 1_099_511_628_211
        }
        return String(digest, radix: 16)
    }

    private static func recentLinkPresentation(for value: String) -> (preview: String, keywords: [String]) {
        let fallback = String(
            localized: "Detected terminal link",
            comment: "Privacy-preserving preview for an unrecognized terminal link"
        )
        if let documentPath = MarkdownLinkIntercept.relativeDocumentCandidatePath(value) {
            let trailingPath = documentPath.split(separator: "/", omittingEmptySubsequences: true)
                .suffix(1)
                .joined(separator: "/")
            return (boundedSafePreview(trailingPath), [])
        }
        guard let components = URLComponents(string: value) else {
            return (boundedSafePreview(fallback), [])
        }

        switch components.scheme?.lowercased() {
        case "http", "https":
            guard let host = components.host, !host.isEmpty else {
                return (boundedSafePreview(fallback), [])
            }
            let safeHost = boundedSafePreview(host)
            return (
                boundedSafePreview(host + components.percentEncodedPath),
                safeHost.isEmpty ? [] : [safeHost]
            )
        case "mailto":
            return (
                boundedSafePreview(
                    String(
                        localized: "Email link",
                        comment: "Privacy-preserving preview for a detected email link"
                    )),
                []
            )
        case nil:
            let redactedValue = value.prefix { $0 != "?" && $0 != "#" }
            let pathComponents = redactedValue.split(separator: "/", omittingEmptySubsequences: true)
            let trailingPath = pathComponents.suffix(1).joined(separator: "/")
            let preview = boundedSafePreview(trailingPath.isEmpty ? String(redactedValue) : trailingPath)
            return (preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fallback : preview, [])
        default:
            return (boundedSafePreview(fallback), [])
        }
    }

    /// Removes unsafe alert-body scalars and limits the preview to 72 characters.
    private static func boundedSafePreview(_ value: String) -> String {
        let safeScalars = value.unicodeScalars.filter {
            !UnicodeHygiene.isUnsafeAlertBodyScalar($0)
        }
        return String(String.UnicodeScalarView(safeScalars).prefix(72))
    }
}
