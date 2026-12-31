import AppKit
import AwesoMuxCore
import DesignSystem
import Foundation
import SwiftUI

/// Per-pane title bar. Renders only in a multi-pane workspace (the workspace
/// title bar already names a lone pane). Sits directly under the pane's focus
/// accent and above the terminal surface. Fixed height + single line: a long
/// title truncates and never reflows the surface (INT-283).
struct PaneTitleBarView: View {
    let session: TerminalSession
    let pane: TerminalPane
    let sessionStore: SessionStore
    let dragCoordinator: PaneDragCoordinator
    /// Closing a pane must discard its native surface (and its agent event-file
    /// watcher + refresh task) — the store close alone only reaps reducer
    /// bookkeeping, so the close button has to pair with `discardSurface` like
    /// every other close path does.
    let runtime: GhosttyRuntime
    /// Passed from the ungated pane-layout parent so a live accessibility
    /// environment update crosses this view's `.equatable()` optimization.
    let reduceTransparency: Bool
    /// The workspace's CURRENT pane titles, snapshotted by the enclosing
    /// `LiveTitleScope`. Display-only OSC title writes don't publish `groups`
    /// (issue #311), so `pane` here can carry a stale title — these are what
    /// the bar shows, and what `==` compares so it repaints when they move.
    var liveTitles: LiveTitles = .unavailable

    @State var isEditing = false
    @State var draft = ""
    @State private var isSuppressingFieldBlurCommit = false
    @FocusState private var isFieldFocused: Bool

    static let height: CGFloat = 24
    static let washOpacity = 0.22

    var body: some View {
        // Computed once — used by both the Text and its a11y label below; this
        // body re-runs whenever ANY pane in the tree is retitled (the session
        // struct flows down by value), so avoid the double string alloc.
        let title = displayedTitle
        return HStack(spacing: 6) {
            // Remote badge leads and the title follows ("host: details") — the
            // host is the pane's stable identity, the title is the long variable
            // part. No greedy `frame(maxWidth:)` (the old 180pt box centered the
            // label and read as a stray gap) and no `layoutPriority` boost: the
            // host can be title-sniffed from a REMOTE-controlled OSC title, so
            // a priority-boosted badge would let a hostile endpoint squeeze the
            // user's own title out of a narrow bar. Equal priority means both
            // truncate proportionally when space runs short.
            if let remoteHost = pane.remotePresentationHost {
                Label("\(remoteHost):", systemImage: "network")
                    .awFont(AwFont.Mono.meta)
                    .foregroundStyle(titleColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(
                        String(
                            localized: "Remote session on \(remoteHost)",
                            comment: "Tooltip for the remote host badge in a pane title bar."
                        )
                    )
                    .accessibilityHidden(true)
            }

            if isEditing {
                TextField("Pane name", text: $draft)
                    .textFieldStyle(.plain)
                    .awFont(AwFont.Mono.meta)
                    .foregroundStyle(titleColor)
                    .focused($isFieldFocused)
                    .onSubmit { commit() }
                    .onExitCommand { isEditing = false }
                    // Clicking away (focus loss) commits, rather than stranding
                    // the bar in edit mode with the drag/close overlays hidden.
                    // `commit()` guards on isEditing so the focus loss
                    // triggered by ⏎/esc themselves doesn't double-fire.
                    .onChange(of: isFieldFocused) { _, focused in
                        guard !focused else { return }
                        if isSuppressingFieldBlurCommit {
                            isSuppressingFieldBlurCommit = false
                            return
                        }
                        commit()
                    }
                    .onAppear {
                        draft = pane.isTitleUserEdited ? pane.title : ""
                        let request = Self.renameFocusRequest(isCurrentlyFocused: isFieldFocused)
                        if request.suppressesBlurCommit {
                            isSuppressingFieldBlurCommit = true
                        }
                        // A reused title bar can retain a true FocusState value.
                        // Recreate the false-to-true edge so SwiftUI asks AppKit
                        // for first responder again without treating that reset
                        // as a click-away commit.
                        isFieldFocused = request.immediateFocus
                        DispatchQueue.main.async {
                            isFieldFocused = request.deferredFocus
                        }
                    }
            } else {
                titleLabel(title)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .frame(height: Self.height)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(barBackground)
        // The AppKit drag source owns the bar's mouse events and disambiguates
        // press-drag (move), double-click (rename), right-click (menu), and
        // single-click (focus). SwiftUI
        // `.onTapGesture(count:2)` + `.contextMenu` can't coexist with the
        // AppKit drag gesture on the same surface. Hosted as an `.overlay`
        // (front), not `.background` — `.background` is not reliably in the
        // hit-test path under SwiftUI (the proven `PaneDragHandle` placement).
        // Suppressed while editing so the TextField keeps first responder.
        .overlay {
            if !isEditing {
                PaneDragSource(
                    sessionID: session.id,
                    paneID: pane.id,
                    coordinator: dragCoordinator,
                    glyphName: "dot.square",
                    onDoubleClick: { beginEditing() },
                    onActivate: { sessionStore.setActivePane(id: pane.id, in: session.id) },
                    contextMenuItems: {
                        [
                            PaneContextMenuItem(
                                title: PaneTitleBarStrings.rename,
                                isEnabled: true,
                                action: { beginEditing() }
                            ),
                            PaneContextMenuItem(
                                title: PaneTitleBarStrings.resetToTerminalTitle,
                                isEnabled: pane.isTitleUserEdited,
                                action: {
                                    sessionStore.resetPaneTitle(
                                        sessionID: session.id, paneID: pane.id
                                    )
                                }
                            ),
                            // Targets the clicked pane, not the session's
                            // active pane — right-clicking a bar should act on
                            // the bar you clicked.
                            PaneContextMenuItem(
                                title: PaneTitleBarStrings.moveToNewWorkspace,
                                isEnabled: sessionStore.canMovePaneToNewWorkspace(
                                    id: pane.id, in: session.id
                                ),
                                action: movePaneToNewWorkspace
                            ),
                            PaneContextMenuItem(
                                title: PaneTitleBarStrings.color,
                                isEnabled: true,
                                children: colorMenuItems()
                            ),
                        ]
                    }
                )
                // Force the source view to fill the bar: an NSViewRepresentable
                // in an `.overlay` can otherwise collapse to its intrinsic
                // (zero) size, leaving most of the bar non-interactive.
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .help("Drag to rearrange · double-click to rename")
                // Pointer-only affordance — its actions are exposed to VoiceOver
                // on the title text above (and via keyboard equivalents
                // elsewhere), so hide the bare source view from a11y.
                .accessibilityHidden(true)
            }
        }
        // Close button — layered ON TOP of the drag source (a later overlay) so
        // its click isn't swallowed by the source filling the bar. Hidden while
        // editing. Sets up the tabs route (a per-tab close affordance).
        .overlay(alignment: .trailing) {
            if !isEditing, session.layout.paneCount > 1 {
                // A real NSButton with `refusesFirstResponder` — clicking it does
                // NOT steal first responder from the terminal surface, so closing
                // a pane behaves EXACTLY like ⌘W (the surface keeps / its sibling
                // reclaims focus instead of blanking). A SwiftUI Button stole
                // focus on click, which broke the surface's vacant-responder
                // reclaim path. Being a real button also keeps VoiceOver semantics.
                PaneCloseButton(tint: titleColor.opacity(0.85)) {
                    // A retained action must not close the workspace after a sibling disappears.
                    guard let current = sessionStore.session(id: session.id),
                        current.layout.paneCount > 1,
                        current.layout.visiblePaneIDs.contains(pane.id)
                    else { return }
                    // Pair the store close with surface disposal — otherwise the
                    // native libghostty surface + its agent event-file watcher +
                    // refresh task leak until the next app-resign sweep.
                    // Final-terminal closing stays on the app's workspace-close path.
                    if case let .pane(closedPaneID)? =
                        sessionStore.closePane(id: pane.id, in: session.id)
                    {
                        runtime.discardSurface(for: closedPaneID)
                        // Same announcement the ⌘W path posts — the two entry
                        // points to the same close must not diverge for
                        // VoiceOver users (WCAG 4.1.3).
                        TerminalAccessibilityAnnouncer.announce(
                            String(
                                localized: "Pane closed",
                                comment: "VoiceOver announcement after the title-bar close button closes a pane."
                            )
                        )
                    }
                }
                // 24×24 hit target meets WCAG 2.5.8 (the bar is 24pt tall, so it
                // fits); the 9pt glyph stays small inside it (a11y).
                .frame(width: 24, height: 24)
                .padding(.trailing, 2)
            }
        }
        // NOT `.combine` — that flattened the close button and the edit field out
        // of the a11y tree, so VoiceOver couldn't reach them. Children stay
        // individually accessible.
        .accessibilityElement(children: .contain)
        // If a keyboard move/swap/close swaps a different pane into this
        // structural slot mid-edit, cancel the edit so a stale draft can't commit
        // against the wrong pane.
        .onChange(of: pane.id) { _, _ in
            isEditing = false
        }
    }

    nonisolated static func bandTreatment(
        for color: PaneColor?,
        reduceTransparency: Bool
    ) -> PaneTitleBarBandTreatment {
        switch color {
        case .palette(let color):
            let accent = color.tintAccent
            return reduceTransparency ? .opaqueMuted(accent) : .wash(accent)
        case nil:
            return .chrome
        }
    }
}

extension PaneTitleBarView: Equatable {
    // Skip re-running `body` when nothing this bar renders changed. The whole
    // session struct flows down by value, so a background agent retitling ANY
    // pane would otherwise re-render EVERY title bar. The bar's output
    // depends only on these — not on focus (the accent lives in TerminalPaneView)
    // and not on the stable store/coordinator/runtime references.
    nonisolated static func == (lhs: PaneTitleBarView, rhs: PaneTitleBarView) -> Bool {
        lhs.pane.id == rhs.pane.id
            // The DISPLAYED title, not just the struct's: a display-only OSC
            // title write leaves `pane.title` untouched here (it doesn't
            // publish `groups`), so comparing the struct alone would report
            // "equal" forever and freeze the bar mid-spinner (issue #311).
            && lhs.displayedTitle == rhs.displayedTitle
            && lhs.pane.title == rhs.pane.title
            && lhs.pane.workingDirectory == rhs.pane.workingDirectory
            && lhs.pane.isTitleUserEdited == rhs.pane.isTitleUserEdited
            && lhs.pane.color == rhs.pane.color
            && lhs.pane.remotePresentationHost == rhs.pane.remotePresentationHost
            && lhs.session.id == rhs.session.id
            && (lhs.session.layout.paneCount > 1) == (rhs.session.layout.paneCount > 1)
            && lhs.reduceTransparency == rhs.reduceTransparency
    }
}

enum PaneTitleBarBandTreatment: Equatable {
    case chrome
    case wash(AwTintAccent)
    case opaqueMuted(AwTintAccent)
}

enum PaneTitleCommit: Equatable {
    case rename(String)
    case reset
    case noChange
}

extension PaneTitleBarView {
    /// Decides what a committed edit means, given the raw input, the pane's
    /// current title, and whether it's already user-frozen.
    /// - blank → reset to live title
    /// - same text AND already frozen → no change
    /// - otherwise → rename (pins/refreezes)
    ///
    /// `nonisolated` so the pure logic is callable off the main actor; the unit
    /// test exercises it directly.
    nonisolated static func resolveCommit(
        input: String,
        current: String,
        isUserEdited: Bool
    ) -> PaneTitleCommit {
        let sanitized = SessionStore.sanitizedTitle(input)
        if sanitized.isEmpty {
            return .reset
        }
        if sanitized == current && isUserEdited {
            return .noChange
        }
        return .rename(sanitized)
    }
}
