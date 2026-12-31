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

    private var accentColor: Color { Color.aw.accentOnChrome(accentResolver.accent) }
    private var accentSoftColor: Color {
        if colorScheme == .light { return Color.aw.accent(accentResolver.accent).opacity(0.12) }
        return Color.aw.accentSoft(accentResolver.accent)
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
            : Color.aw.border2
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
                    : Color.aw.surface.chrome2.opacity(0.72),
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
        .foregroundStyle(isBrowsingFiles ? accentColor : Color.aw.text2)
        .help(filesToggleHelp)
        .disabled(!canBrowseFiles)
        .opacity(canBrowseFiles ? 1 : 0.45)
        .accessibilityLabel(
            String(
                localized: isBrowsingFiles ? "Back to document" : "Browse Markdown files",
                comment: "Accessibility label for the document viewer's Files toggle button"
            )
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

// MARK: - DocumentRevisionPill

private struct DocumentRevisionPill: View {
    let revision: LineDiffCount.ExternalEdit
    let onDismiss: () -> Void
    let onInteractionChanged: (Bool) -> Void

    @State private var isHovering = false
    @FocusState private var isKeyboardFocused: Bool
    @AccessibilityFocusState private var accessibilityTarget: AccessibilityTarget?

    private enum AccessibilityTarget: Hashable {
        case label
        case dismiss
    }

    private static let dismissLabel = String(
        localized: "Dismiss revision indicator",
        comment: "Tooltip and accessibility label for the button that hides the document revision indicator"
    )

    private var label: String {
        revision.displayLabel
    }

    var body: some View {
        HStack(spacing: 5) {
            Text(label)
                .awFont(AwFont.Mono.meta)
                .lineLimit(1)
                .accessibilityFocused($accessibilityTarget, equals: .label)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
            }
            .buttonStyle(.plain)
            // 24×24 hit target meets WCAG 2.5.8, same as the tab pill's close
            // X; contentShape makes the whole frame clickable, not the glyph.
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
            .foregroundStyle(Color.aw.text2)
            .help(Self.dismissLabel)
            .accessibilityLabel(Self.dismissLabel)
            .focused($isKeyboardFocused)
            .accessibilityFocused($accessibilityTarget, equals: .dismiss)
        }
        .foregroundStyle(Color.aw.text)
        .padding(.leading, 7)
        .padding(.trailing, 2)
        // Same pill height as the Files toggle and tab pills; the dismiss
        // button keeps its 24pt hit target.
        .frame(height: DocumentTabStripView.pillHeight)
        .background(Color.aw.surface.chrome2.opacity(0.72), in: RoundedRectangle(cornerRadius: 5))
        .overlay {
            RoundedRectangle(cornerRadius: 5)
                .stroke(Color.aw.border2, lineWidth: 0.5)
        }
        // Full-bar frame so hover/interaction tracking spans the whole 28pt
        // strip, matching the Files toggle's click target.
        .frame(height: DocumentTabStripView.height)
        .onHover { hovering in
            isHovering = hovering
            reportInteraction(hovering: hovering)
        }
        .onChange(of: isKeyboardFocused) { _, _ in
            reportInteraction()
        }
        .onChange(of: accessibilityTarget) { _, _ in
            reportInteraction()
        }
    }

    private func reportInteraction(hovering: Bool? = nil) {
        onInteractionChanged(
            (hovering ?? isHovering) || isKeyboardFocused || accessibilityTarget != nil
        )
    }
}

// MARK: - DocumentTabPill

/// A single tab pill: title (selects on click) + first-responder-safe close X.
/// Selected styling reuses the Files-pill treatment (accent-soft fill, accent
/// stroke, accent text) so selection is a fill+stroke shape change, not a
/// color-only signal (WCAG 1.4.1); under Increase Contrast the accent stroke
/// goes fully opaque.
private struct DocumentTabPill: View {
    let tab: PaneTab
    let title: String
    let terminalState: AwState?
    /// 1-based position and count, spoken so VoiceOver reads
    /// "plan.md, tab 2 of 4, selected".
    let tabIndex: Int
    let tabCount: Int
    let isCompanion: Bool
    let isSelected: Bool
    let accentColor: Color
    let accentSoftColor: Color
    let increasedContrast: Bool
    let taskProgress: TaskProgress?
    let compactRevision: LineDiffCount.ExternalEdit?
    let onSelect: () -> Bool
    let onBecameKeyboardFocused: () -> Void
    let onRevealRevision: () -> Void
    let onClose: () -> Void

    @State private var isHovering = false
    @FocusState private var isKeyboardFocused: Bool

    var body: some View {
        HStack(spacing: 0) {
            Button(action: select) {
                HStack(spacing: 4) {
                    Image(systemName: typeIcon)
                        .accessibilityHidden(true)
                    Text(title)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let terminalState, terminalState != .idle {
                        StatusDot(terminalState, animatesThinking: false)
                            .accessibilityHidden(true)
                    }
                    if let taskProgress {
                        Text("\(taskProgress.done)/\(taskProgress.total)")
                            .foregroundStyle(Color.aw.text2)
                            .layoutPriority(1)
                            .accessibilityHidden(true)
                    }
                }
                .awFont(AwFont.Mono.meta)
                .frame(maxWidth: 160, alignment: .leading)
                .padding(.leading, 7)
                .padding(.trailing, 5)
                .frame(height: DocumentTabStripView.pillHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable()
            .focused($isKeyboardFocused)
            // Suppress the system ring; the accent `awFocusRing` below is the
            // keyboard-only focus indicator.
            .focusEffectDisabled()
            .onKeyPress(keys: [.space, .return], phases: .down) { press in
                guard press.modifiers.subtracting(.capsLock).isEmpty else { return .ignored }
                select()
                return .handled
            }
            .awFocusRing(isKeyboardFocused, cornerRadius: 5)
            .foregroundStyle(titleColor)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .onChange(of: isKeyboardFocused) { _, focused in
                if focused { onBecameKeyboardFocused() }
            }

            if let compactRevision {
                revisionMarker(compactRevision)
            }

            // Constant tint: PaneCloseButton applies its tint once at creation
            // (hot-path guard), so a hover/selection-dependent color would go
            // stale after mount. `text` at 0.85 reads on every pill fill.
            PaneCloseButton(
                tint: Color.aw.text.opacity(0.85),
                accessibilityLabel: String(
                    localized: "Close \(title)",
                    comment: "Accessibility label and tooltip for a document tab's close button"
                ),
                allowsKeyboardFocus: isCompanion,
                action: onClose
            )
            // 24×24 hit target meets WCAG 2.5.8, same as the terminal bar's X.
            .frame(width: 24, height: 24)
        }
        .background(fillColor, in: RoundedRectangle(cornerRadius: 5))
        .overlay {
            RoundedRectangle(cornerRadius: 5)
                .stroke(strokeColor, lineWidth: 0.5)
        }
        .onHover { isHovering = $0 }
        .help(title)
    }

    private func revisionMarker(_ revision: LineDiffCount.ExternalEdit) -> some View {
        let label = revision.displayLabel
        return Button(action: onRevealRevision) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 9, weight: .semibold))
                .frame(width: 18, height: 18)
                .background(accentSoftColor, in: Circle())
        }
        .buttonStyle(.plain)
        .frame(width: 24, height: 24)
        .contentShape(Rectangle())
        .foregroundStyle(accentColor)
        .help(label)
        .accessibilityLabel(
            String(
                localized: "\(title): \(label)",
                comment: "Accessibility label for a compact document revision indicator"
            )
        )
        .accessibilityHint(
            String(
                localized: "Show revision details",
                comment: "Accessibility hint for a compact document revision indicator"
            ))
    }

    private func select() {
        _ = onSelect()
    }

    private var titleColor: Color {
        if isSelected { return accentColor }
        return isHovering ? Color.aw.text : Color.aw.text2
    }

    private var fillColor: Color {
        if isSelected { return accentSoftColor }
        return isHovering
            ? Color.aw.surface.chrome2
            : Color.aw.surface.chrome2.opacity(0.72)
    }

    private var strokeColor: Color {
        guard isSelected else { return Color.aw.border2 }
        return increasedContrast ? accentColor : accentColor.opacity(0.35)
    }

    private var typeIcon: String {
        if let terminal = tab.terminal { return terminal.isBrowser ? "globe" : "terminal" }
        switch tab.document?.generatedDocumentKind {
        case .branchChanges: return "arrow.triangle.branch"
        case .githubIssue: return "exclamationmark.circle"
        case .pullRequest: return "arrow.triangle.pull"
        case .agentTranscript: return "text.bubble"
        default: return "doc.text"
        }
    }

    private var accessibilityLabel: String {
        var parts = [title]
        if let terminalState {
            parts.append(String(localized: "Terminal"))
            parts.append(terminalState.label)
        } else if tab.document?.generatedDocumentKind == nil {
            parts.append(String(localized: "Markdown"))
        }
        // The pill is the first thing VoiceOver lands on when switching tabs,
        // so it is where "this one is a generated, read-only transcript" has to
        // be audible. Without it a rendered transcript is indistinguishable by
        // ear from the user's own editable Markdown sitting next to it.
        switch tab.document?.generatedDocumentKind {
        case .agentTranscript:
            parts.append(
                String(
                    localized: "rendered transcript, read-only",
                    comment:
                        "Spoken qualifier on a document tab that holds a generated agent transcript"
                ))
        case .branchChanges:
            parts.append(
                String(
                    localized: "rendered branch diff, read-only",
                    comment:
                        "Spoken qualifier on a document tab that holds a generated branch diff"
                ))
        case .pullRequest:
            parts.append(
                String(localized: "live pull request, read-only", comment: "Spoken qualifier on a live pull request tab"))
        case .githubIssue:
            parts.append(String(localized: "GitHub issue, read-only", comment: "Spoken qualifier for an issue tab"))
        case .unknown:
            parts.append(
                String(
                    localized: "generated document, read-only",
                    comment: "Spoken qualifier on a document tab whose generated provenance is unknown"
                ))
        case nil:
            break
        }
        if let taskProgress {
            parts.append(
                LocalizedPluralStrings.documentTaskProgress(
                    done: taskProgress.done,
                    total: taskProgress.total
                ))
        }
        if isCompanion {
            parts.append(String(localized: "Tab below the terminal"))
        } else {
            parts.append(
                String(
                    localized: "tab \(tabIndex) of \(tabCount)",
                    comment: "Position of a document tab within its tab strip"
                ))
        }
        return parts.joined(separator: ", ")
    }
}
