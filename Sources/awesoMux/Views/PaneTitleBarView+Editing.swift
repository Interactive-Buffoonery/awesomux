import AppKit
import AwesoMuxCore
import DesignSystem
import Foundation
import SwiftUI

extension PaneTitleBarView {

    private static func swatchColor(for color: WorkspaceGroupColor) -> NSColor {
        NSColor(ProjectTint.color(for: color))
    }

    func colorMenuItems() -> [PaneContextMenuItem] {
        // A neutral swatch keeps Default aligned with the palette entries.
        let defaultColor = PaneContextMenuItem(
            title: PaneTitleBarStrings.defaultColor,
            isEnabled: true,
            action: { sessionStore.setPaneColor(sessionID: session.id, paneID: pane.id, color: nil) },
            swatch: NSColor.tertiaryLabelColor,
            isChecked: pane.color == nil
        )
        let legacyCurrentColor: [PaneContextMenuItem]
        if case .palette(let color) = pane.color,
            !WorkspaceGroupColor.pickerCases.contains(color)
        {
            legacyCurrentColor = [
                PaneContextMenuItem(
                    title: color.displayName,
                    isEnabled: false,
                    swatch: Self.swatchColor(for: color),
                    isChecked: true
                )
            ]
        } else {
            legacyCurrentColor = []
        }
        let colors = WorkspaceGroupColor.pickerCases.map { color in
            PaneContextMenuItem(
                title: color.displayName,
                isEnabled: true,
                action: {
                    sessionStore.setPaneColor(
                        sessionID: session.id, paneID: pane.id, color: .palette(color)
                    )
                },
                swatch: Self.swatchColor(for: color),
                isChecked: pane.color == .palette(color)
            )
        }
        return [defaultColor] + legacyCurrentColor + colors
    }

    /// Chrome background matching the bottom path bar (`Color.awesoMux.surface.chrome`
    /// + a `border2` hairline), so the top title bar and bottom path bar read as
    /// a matched pair of chrome bands framing the terminal. The border sits at
    /// the BOTTOM here (the path bar's is on top), so each border faces the
    /// terminal. Deliberately app-chrome, not terminal-bg-derived — the symmetry
    /// with the path bar is the point.
    ///
    /// Normal mode keeps the 0.22 wash shipped by INT-554. Reduce Transparency
    /// selects a precomposited opaque DesignSystem fill with the same muted hue,
    /// avoiding both a translucent layer and the contrast loss of raising alpha.
    var barBackground: some View {
        Group {
            switch Self.bandTreatment(
                for: pane.color,
                reduceTransparency: reduceTransparency
            ) {
            case .chrome:
                Color.awesoMux.surface.chrome
            case .wash(let accent):
                Color.awesoMux.surface.chrome
                    .overlay { Color.awesoMux.tint(accent).opacity(Self.washOpacity) }
            case .opaqueMuted(let accent):
                Color.awesoMux.paneTitleBand(accent)
            }
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.awesoMux.border2)
                .frame(height: 0.5)
        }
    }

    // The bar is opaque chrome (matching the path bar), so the text reads
    // against chrome — no terminal-background contrast tuning needed.
    var titleColor: Color {
        Color.awesoMux.text
    }

    nonisolated struct RenameFocusRequest {
        let suppressesBlurCommit: Bool
        let immediateFocus: Bool
        let deferredFocus: Bool
    }

    /// The focus transition needed when inline rename appears. A retained true
    /// FocusState still needs a real edge before SwiftUI asks AppKit to focus
    /// the newly inserted field.
    nonisolated static func renameFocusRequest(
        isCurrentlyFocused: Bool
    ) -> RenameFocusRequest {
        RenameFocusRequest(
            suppressesBlurCommit: isCurrentlyFocused,
            immediateFocus: false,
            deferredFocus: true
        )
    }

    /// The pane snapshot can lag its live title (issue #311).
    nonisolated static func displayTitle(title: String, workingDirectory: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { return trimmed }
        let basename = (workingDirectory as NSString).lastPathComponent
        return basename.isEmpty ? workingDirectory : basename
    }

    nonisolated var displayedTitle: String {
        Self.displayTitle(
            title: liveTitles.paneTitle(for: pane),
            workingDirectory: pane.workingDirectory
        )
    }

    nonisolated static func accessibilityLabel(for pane: TerminalPane, title: String) -> String {
        guard let remoteHost = pane.remotePresentationHost else {
            return String(
                localized: "Pane: \(title)",
                comment: "VoiceOver label for a local terminal pane title."
            )
        }
        // Host first, matching the visual "host: title" order of the bar.
        return String(
            localized: "Remote pane on \(remoteHost): \(title)",
            comment: "VoiceOver label for a remote terminal pane, naming the host first and then the title."
        )
    }

    /// The displayed title — the semantic element that carries the pointer-only
    /// affordances (double-click rename / context-menu reset) as accessibility
    /// actions so VoiceOver/keyboard users reach them via the rotor.
    /// Reset is offered ONLY when the pane is actually pinned — otherwise
    /// it'd be a no-op action; the palette "Reset Pane Title" command is the
    /// general keyboard path.
    ///
    /// Color actions are mirrored here as flat `.accessibilityActions` — the
    /// AppKit "Color…" submenu is not reliably reachable by VoiceOver, so each
    /// color (plus "Clear") gets its own rotor action, matching the pattern that
    /// `SidebarGroupView` uses for workspace-group color (INT-554).
    @ViewBuilder
    func titleLabel(_ title: String) -> some View {
        let colorSuffix = Self.colorName(for: pane.color).map { ", \($0) tint" } ?? ""
        let base = Text(title)
            .awFont(AwFont.Mono.meta)
            .foregroundStyle(titleColor)
            .lineLimit(1)
            .truncationMode(.tail)
            .accessibilityLabel(Self.accessibilityLabel(for: pane, title: title) + colorSuffix)
            .accessibilityAction(named: Text(PaneTitleBarStrings.rename)) { beginEditing() }
        if pane.isTitleUserEdited {
            moveAccessibilityAction(
                to:
                    base
                    .accessibilityAction(named: Text(PaneTitleBarStrings.resetToTerminalTitle)) {
                        sessionStore.resetPaneTitle(sessionID: session.id, paneID: pane.id)
                    }
                    .accessibilityActions {
                        colorAccessibilityActions()
                    }
            )
        } else {
            moveAccessibilityAction(
                to:
                    base
                    .accessibilityActions {
                        colorAccessibilityActions()
                    }
            )
        }
    }
}

extension PaneTitleBarView {

    @ViewBuilder
    private func moveAccessibilityAction<Content: View>(to content: Content) -> some View {
        if sessionStore.canMovePaneToNewWorkspace(id: pane.id, in: session.id) {
            content.accessibilityAction(named: Text(PaneTitleBarStrings.moveToNewWorkspace)) {
                movePaneToNewWorkspace()
            }
        } else {
            content
        }
    }

    /// Flat color actions for VoiceOver — mirrors the "Color…" context-menu
    /// submenu as individually reachable rotor entries. "Clear" is shown only
    /// when a color is already set; each unselected palette entry is shown so the
    /// user can switch directly without going through None first (selected color
    /// is filtered out — `false` is pane-absent only, not an idempotent no-op).
    ///
    /// Each action posts a WCAG 4.1.3 status announcement so VoiceOver confirms
    /// the color change even when focus stays on the same element.
    @ViewBuilder
    private func colorAccessibilityActions() -> some View {
        if pane.color != nil {
            Button("Clear Pane Color") {
                sessionStore.setPaneColor(sessionID: session.id, paneID: pane.id, color: nil)
                TerminalAccessibilityAnnouncer.announce(
                    String(
                        localized: "Pane color cleared",
                        comment: "VoiceOver status message after clearing a pane's name-plate color."
                    )
                )
            }
        }
        ForEach(WorkspaceGroupColor.pickerCases, id: \.self) { color in
            if pane.color != .palette(color) {
                Button("Set Pane Color to \(color.displayName)") {
                    sessionStore.setPaneColor(
                        sessionID: session.id, paneID: pane.id, color: .palette(color)
                    )
                    TerminalAccessibilityAnnouncer.announce(
                        String(
                            localized: "Pane color set to \(color.displayName)",
                            comment:
                                "VoiceOver status message after setting a pane's name-plate color. The placeholder is a color name such as 'Teal' or 'Mauve'."
                        )
                    )
                }
            }
        }
    }

    private static func colorName(for color: PaneColor?) -> String? {
        switch color {
        case .palette(let color): color.displayName
        case nil: nil
        }
    }

    func beginEditing() {
        draft = pane.isTitleUserEdited ? pane.title : ""
        isEditing = true
    }

    func movePaneToNewWorkspace() {
        guard sessionStore.movePaneToNewWorkspace(id: pane.id, in: session.id) != nil else {
            return
        }
        TerminalAccessibilityAnnouncer.announce(
            String(
                localized: "Moved pane to a new workspace",
                comment:
                    "VoiceOver announcement after moving the active pane out into a workspace of its own."
            )
        )
    }

    func commit() {
        // Guard so the focus-loss `onChange` and ⏎/esc can't double-commit: the
        // first to fire flips isEditing false and the rest no-op.
        guard isEditing else { return }
        defer { isEditing = false }
        // `pane.title`, not the live one: the only outcome `current` decides is
        // `.noChange`, which `resolveCommit` gates on `isUserEdited` — and a
        // user-edited pane's title is frozen, so no display-only write can have
        // moved it out from under the struct. Every other input renames, where
        // `current` is irrelevant.
        switch Self.resolveCommit(
            input: draft,
            current: pane.title,
            isUserEdited: pane.isTitleUserEdited
        ) {
        case let .rename(title):
            sessionStore.renamePane(sessionID: session.id, paneID: pane.id, title: title)
        case .reset:
            sessionStore.resetPaneTitle(sessionID: session.id, paneID: pane.id)
        case .noChange:
            break
        }
    }
}

/// The pane title bar's close button. A real `NSButton` (so VoiceOver reads a
/// button) with `refusesFirstResponder = true` — clicking it does NOT pull
/// first responder off the terminal surface, so closing a pane via the title
/// bar behaves exactly like ⌘W instead of blanking the surviving terminal until
/// it's clicked. A SwiftUI `Button` stole first responder on click, which broke
/// the libghostty surface's "reclaim focus only when the responder is vacant"
/// path (see `GhosttySurfaceContainerView` focus gating).
///
/// Shared (not `private`) so the document tab strip's per-tab close X reuses
/// the exact same first-responder-safe close affordance — a SwiftUI `Button`
/// there stole focus on click and blanked the surviving terminal when the
/// split collapsed.
struct PaneCloseButton: NSViewRepresentable {
    let tint: Color
    /// Spoken label + tooltip — the terminal bar says "Close pane", the document
    /// bar says "Close document", so the affordance is not generically named.
    var accessibilityLabel: String = "Close pane"
    var allowsKeyboardFocus = false
    let action: () -> Void

    func makeNSView(context: Context) -> NSButton {
        Self.makeButton(
            tint: tint,
            accessibilityLabel: accessibilityLabel,
            target: context.coordinator,
            allowsKeyboardFocus: allowsKeyboardFocus
        )
    }

    func updateNSView(_ nsView: NSButton, context: Context) {
        context.coordinator.action = action
        // A document tab keeps its pill identity when the inline Files browser
        // replaces its file, so the label set at make time can name the OLD
        // file. Change-guarded to keep the sibling-retitle hot path free of
        // per-update AppKit writes.
        if nsView.toolTip != accessibilityLabel {
            nsView.setAccessibilityLabel(accessibilityLabel)
            nsView.toolTip = accessibilityLabel
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(action: action)
    }

    /// Builds the configured `NSButton`, wiring its target/action to `target`.
    /// Extracted from `makeNSView` so the first-responder-safe configuration is
    /// exercisable in tests without forging a `Context`.
    static func makeButton(
        tint: Color,
        accessibilityLabel: String,
        target: Coordinator,
        allowsKeyboardFocus: Bool = false
    ) -> NSButton {
        let button = NSButton()
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.imagePosition = .imageOnly
        button.image = NSImage(
            systemSymbolName: "xmark",
            accessibilityDescription: accessibilityLabel
        )
        button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9, weight: .bold)
        button.refusesFirstResponder = !allowsKeyboardFocus
        button.setButtonType(.momentaryChange)
        button.target = target
        button.action = #selector(Coordinator.fire)
        button.setAccessibilityLabel(accessibilityLabel)
        button.toolTip = accessibilityLabel
        // `tint` is constant — set it once here, not on every updateNSView (which
        // runs on every sibling retitle and would alloc a throwaway NSColor on the
        // hot path).
        button.contentTintColor = NSColor(tint)
        return button
    }

    final class Coordinator: NSObject {
        var action: () -> Void
        init(action: @escaping () -> Void) {
            self.action = action
        }

        @objc func fire() {
            action()
        }
    }
}
