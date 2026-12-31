import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

// MARK: - DocumentTabStripView

struct WorkspaceTabActions {
    let newShell: () -> Void
    let newLocalShell: () -> Void
    let openTerminalBrowser: () -> Void
    let openMarkdown: () -> Void
    let openBranchChanges: () -> Void
    let openPullRequest: () -> Void
    let openGitHubIssue: () -> Void
    let toggleCompanion: (TerminalSession.ID) -> Void
    let closeTerminal: (TerminalSession.ID, TerminalPane.ID) -> Void
}

extension EnvironmentValues {
    @Entry var workspaceTabActions: WorkspaceTabActions?
}

struct DocumentTabStripView: View {
    let group: AwesoMuxCore.DocumentGroup
    let session: TerminalSession
    var isCompanion = false
    var isBrowsingFiles = false
    var canBrowseFiles = false
    var filesToggleHelp = ""
    @Environment(\.awAccent) private var accentResolver
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.workspaceTabActions) private var actions
    var selectedTaskProgress: TaskProgress?
    var revisionIndicators = DocumentRevisionIndicatorState()
    let onSelectTab: (UUID) -> Bool
    var onCloseTab: (DocumentPane) -> Void = { _ in }
    var onExpandRevision: (DocumentPane) -> Void = { _ in }
    var onDismissRevision: () -> Void = {}
    var onRevisionInteractionChanged: (Bool) -> Void = { _ in }
    var onToggleFiles: () -> Void = {}

    /// Include the terminal panes' focus-accent reservation so the strip's
    /// total chrome height matches an accent band plus title bar. Pills center
    /// within the full strip rather than a title-bar-only sub-band.
    static let height: CGFloat = PaneTitleBarView.height + PaneFocusAccent.reservedHeight

    static let pillHeight: CGFloat = PaneTitleBarView.height

    private var accentColor: Color { Color.awesoMux.accentOnChrome(accentResolver.accent) }
    private var accentSoftColor: Color {
        if colorScheme == .light { return Color.awesoMux.accent(accentResolver.accent).opacity(0.12) }
        return Color.awesoMux.accentSoft(accentResolver.accent)
    }

    private var increasedContrast: Bool { colorSchemeContrast == .increased }

    private var displayedEntries: [PaneTab] {
        if isCompanion, let tab = group.companionTab { return [tab] }
        return group.stripEntries
    }

    private var displayedTabID: UUID? {
        isCompanion ? group.companion?.tabID : group.selectedTabID
    }

    var body: some View {
        HStack(spacing: 6) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(Array(displayedEntries.enumerated()), id: \.element.id) { index, tab in
                            if let pane = tab.terminal {
                                LiveTitleScope(sessionID: session.id, reads: .paneTitle(pane.id)) { titles in
                                    pill(
                                        tab, title: pane.isBrowser ? String(localized: "Terminal Browser") : titles.paneTitle(for: pane),
                                        index: index, proxy: proxy)
                                }
                                .id(tab.id)
                            } else if let document = tab.document {
                                pill(tab, title: document.title, index: index, proxy: proxy)
                                    .id(tab.id)
                            }
                        }
                    }
                }
                .scrollIndicators(.hidden)
                // Keep the selected or keyboard-focused pill visible when the
                // strip overflows. Known cosmetic flake: a tab appended AND
                // selected in the same transaction may not have laid out yet,
                // so this scrollTo can no-op; the next selection change
                // self-heals it.
                .onChange(of: displayedTabID) { _, newValue in
                    proxy.scrollTo(newValue)
                }
                .onAppear {
                    proxy.scrollTo(displayedTabID)
                }
            }
            if let revision = expandedRevision {
                DocumentRevisionPill(
                    revision: revision,
                    onDismiss: onDismissRevision,
                    onInteractionChanged: onRevisionInteractionChanged
                )
            }
            if isCompanion, let actions {
                let title = KeyboardShortcutCatalog.companionTabTitle(isCompanion: true)
                Button {
                    actions.toggleCompanion(session.id)
                } label: {
                    Image(systemName: "rectangle.on.rectangle")
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .help(title)
            }
            if !isCompanion, group.selectedTab != nil { filesToggle }
            if !isCompanion, let actions {
                Menu {
                    if let companion = group.companionTab {
                        Button {
                            _ = onSelectTab(companion.id)
                        } label: {
                            if let pane = companion.terminal {
                                LiveTitleScope(sessionID: session.id, reads: .paneTitle(pane.id)) { titles in
                                    menuLabel(titles.paneTitle(for: pane), icon: "terminal", isOpen: true)
                                }
                            } else if let document = companion.document {
                                menuLabel(document.title, icon: "doc.text", isOpen: true)
                            }
                        }
                        Divider()
                    }
                    Button {
                        actions.openTerminalBrowser()
                    } label: {
                        menuLabel(
                            String(localized: "Terminal Browser"), icon: "globe",
                            isOpen: group.entries.contains { $0.terminal?.isBrowser == true })
                    }
                    let activePaneIsRemote = session.activePane?.executionPlan.remoteTarget != nil
                    Button(action: actions.newShell) {
                        Label(
                            activePaneIsRemote ? String(localized: "New Remote Terminal") : String(localized: "Shell"),
                            systemImage: "terminal"
                        )
                    }
                    if activePaneIsRemote {
                        Button(action: actions.newLocalShell) {
                            Label(String(localized: "New Local Terminal"), systemImage: "terminal")
                        }
                    }
                    Button {
                        actions.openMarkdown()
                    } label: {
                        menuLabel(
                            String(localized: "Markdown File…"), icon: "doc.text",
                            isOpen: group.tabs.contains { $0.generatedDocumentKind == nil }
                        )
                    }
                    Button {
                        actions.openBranchChanges()
                    } label: {
                        menuLabel(
                            String(localized: "Branch Changes"), icon: "arrow.triangle.branch",
                            isOpen: group.tabs.contains { $0.generatedDocumentKind == .branchChanges }
                        )
                    }
                    Button {
                        actions.toggleCompanion(session.id)
                    } label: {
                        Label(
                            KeyboardShortcutCatalog.companionTabTitle(isCompanion: group.companion != nil),
                            systemImage: "rectangle.split.2x1"
                        )
                    }
                    .disabled(!session.layout.canToggleCompanion || (group.companion == nil && isBrowsingFiles))
                    Button {
                        actions.openPullRequest()
                    } label: {
                        menuLabel(
                            String(localized: "Pull Request…"), icon: "arrow.triangle.pull",
                            isOpen: group.tabs.contains { $0.pullRequestIdentity != nil }
                        )
                    }
                    Button {
                        actions.openGitHubIssue()
                    } label: {
                        menuLabel(
                            KeyboardShortcutCatalog.openGitHubIssueTitle, icon: "exclamationmark.circle",
                            isOpen: group.tabs.contains { $0.issueIdentity != nil }
                        )
                    }
                } label: {
                    Image(systemName: "plus")
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel(String(localized: "Open tab"))
                .help(String(localized: "Open tab"))
            }
        }
        .padding(.horizontal, 8)
        .frame(height: Self.height)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DocumentPaneChrome.barBackground)
        .background {
            DocumentTabStripAnchorView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            isCompanion
                ? String(localized: "Tab below the terminal")
                : String(
                    localized: "Tabs",
                    comment: "Accessibility label for the document viewer's tab strip"
                ))
    }
}

extension DocumentTabStripView {
    private func menuLabel(_ title: String, icon: String, isOpen: Bool) -> some View {
        Label(title, systemImage: isOpen ? "checkmark" : icon)
    }

    private func pill(_ tab: PaneTab, title: String, index: Int, proxy: ScrollViewProxy) -> some View {
        let indicator = tab.document.flatMap { revisionIndicators.indicator(for: $0) }
        let state = tab.terminal.map { pane in
            pane.unreadNotificationCount > 0 ? AwState.needs : pane.effectiveChromeState.awState
        }
        return DocumentTabPill(
            tab: tab,
            title: title,
            terminalState: state,
            tabIndex: index + 1,
            tabCount: displayedEntries.count,
            isCompanion: isCompanion,
            isSelected: isCompanion ? tab.terminal?.id == session.activePaneID : tab.id == group.selectedTabID,
            accentColor: accentColor,
            accentSoftColor: accentSoftColor,
            increasedContrast: increasedContrast,
            taskProgress: tab.id == displayedTabID && tab.document != nil ? selectedTaskProgress : nil,
            compactRevision: tab.document.flatMap {
                shouldShowCompactIndicator(indicator, for: $0) ? indicator?.revision : nil
            },
            onSelect: { onSelectTab(tab.id) },
            onBecameKeyboardFocused: { proxy.scrollTo(tab.id) },
            onRevealRevision: {
                if let document = tab.document { onExpandRevision(document) }
            },
            onClose: {
                if let document = tab.document {
                    onCloseTab(document)
                } else {
                    actions?.closeTerminal(session.id, tab.id)
                }
            }
        )
    }

    private var expandedRevision: LineDiffCount.ExternalEdit? {
        guard !isBrowsingFiles,
            let tab = isCompanion ? group.companionTab?.document : group.selectedTab,
            let indicator = revisionIndicators.indicator(for: tab),
            indicator.presentation == .expanded
        else {
            return nil
        }
        return indicator.revision
    }

    private func shouldShowCompactIndicator(
        _ indicator: DocumentRevisionIndicatorState.Indicator?,
        for tab: DocumentPane
    ) -> Bool {
        guard let indicator else { return false }
        return tab.id != displayedTabID || indicator.presentation == .compact
    }

    private var filesToggle: some View {
        let strokeColor =
            isBrowsingFiles
            ? (increasedContrast ? accentColor : accentColor.opacity(0.35))
            : Color.awesoMux.border2
        return Button(action: onToggleFiles) {
            Label(
                isBrowsingFiles ? "Document" : "Files",
                systemImage: isBrowsingFiles ? "doc.text" : "folder"
            )
            .labelStyle(.titleAndIcon)
            .awFont(AwFont.Mono.meta)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .frame(height: Self.pillHeight)
            .background(
                isBrowsingFiles
                    ? accentSoftColor
                    : Color.awesoMux.surface.chrome2.opacity(0.72),
                in: RoundedRectangle(cornerRadius: 5)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 5)
                    .stroke(strokeColor, lineWidth: 0.5)
            }
            // Full-bar frame before contentShape: the visible pill is 24pt
            // but the click target spans the whole 28pt strip.
            .frame(height: Self.height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isBrowsingFiles ? accentColor : Color.awesoMux.text2)
        .help(filesToggleHelp)
        .disabled(!canBrowseFiles)
        .opacity(canBrowseFiles ? 1 : 0.45)
        .accessibilityLabel(
            isBrowsingFiles
                ? String(
                    localized: "Back to document",
                    comment: "Accessible label for returning from the Markdown file browser to its document"
                )
                : String(localized: "Browse Markdown files", comment: "Accessibility label to open the Markdown file browser.")
        )
        .accessibilityHint(filesToggleHelp)
    }
}

/// Marks the strip's frame so Control-Tab from a terminal can land on the
/// first or last key-view target inside it. Hits pass through to the pills.
private struct DocumentTabStripAnchorView: NSViewRepresentable {
    func makeNSView(context: Context) -> AnchorView {
        AnchorView()
    }

    func updateNSView(_ nsView: AnchorView, context: Context) {}

    final class AnchorView: NSView {
        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            identifier = DocumentKeyViewTraversal.tabStripIdentifier
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override var acceptsFirstResponder: Bool { false }
    }
}
