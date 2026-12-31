import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

struct AppTitlebarView: View {
    let session: TerminalSession?
    let sessionStore: SessionStore
    // The two titlebar zones are anchored to the column they describe — brand
    // over the sidebar, workspace cluster over the content pane — so the
    // wide-monitor empty space reads as intentional negative space between
    // two anchored elements rather than vacuum around a centered cluster.
    // Persistent-mode divider drags reach the titlebar through
    // `hostPresentation` (settled per drag frame), not a live-width mirror.
    let sidebarPosition: AppearanceConfig.SidebarPosition
    let hostPresentation: SidebarHostPresentationState
    private var layoutPolicy: SidebarPresentationLayoutPolicy {
        SidebarPresentationLayoutPolicy(position: sidebarPosition)
    }

    // Read the accent from the environment (published by AppearanceBridge)
    // rather than the bare `Color.aw.accent` getter. The bare getter reads the
    // `AwAccentRuntime.current` mailbox, and reading that mailbox in a view
    // body establishes no SwiftUI dependency — so the folder icon kept its
    // first-rendered (default) accent and only picked up a non-peach accent
    // once a workspace switch forced AppTitlebarView to re-render (INT-712).
    @Environment(\.awAccent) private var accentResolver

    @State private var isEditingTitle = false
    @State private var titleDraft = ""
    @FocusState private var isTitleFieldFocused: Bool
    /// Guards the blur-commit `onChange` below against the synthetic
    /// false→true edge `onAppear` forces to work around `@FocusState` not
    /// re-firing `makeFirstResponder` for a same-value write (#220) — without
    /// this, that synthetic transition reads as a user click-away and
    /// prematurely commits/dismisses the field it just opened.
    @State private var isSuppressingTitleBlurCommit = false

    @ViewBuilder
    var body: some View {
        NativeTitlebar { native in
            GeometryReader { proxy in
                titlebarContent(titlebarWidth: proxy.size.width, native: native)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
        }
        // Keyed on the OPTIONAL id, and on `body` rather than inside
        // `workspaceCluster`: that function only renders under `if let session`,
        // so a guard placed there is torn down by the very nil transition it
        // needs to catch — leaving a live draft to commit against whichever
        // workspace is selected next.
        .onChange(of: session?.id) { _, _ in
            isEditingTitle = false
            titleDraft = ""
        }
        .background {
            Color.clear
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
                .allowsWindowActivationEvents(true)
        }
        // Pane focus bands provide the terminal-side separator; the sidebar stays seamless.
    }

    // Static titlebar (#77): hidden and overlay share one constant lockup
    // reservation via `titlebarReservationWidth`, so hover-reveal moves nothing
    // up here — the brand stays put and the workspace title keeps its anchor
    // while the sidebar slides in the body below. Only persistent mode varies,
    // mirroring the live column during divider drags.
    private func titlebarContent(titlebarWidth: CGFloat, native: NativeTitlebarGeometry) -> some View {
        titlebarColumns(
            geometry: layoutPolicy.titlebarGeometry(
                titlebarWidth: titlebarWidth,
                visibleSidebarWidth: hostPresentation.titlebarReservationWidth(leadingInset: native.leadingInset),
                trafficLightClearance: native.leadingInset
            ),
            native: native
        )
    }

    private func titlebarColumns(geometry: AppTitlebarLayoutGeometry, native: NativeTitlebarGeometry) -> some View {
        HStack(spacing: 0) {
            if sidebarPosition == .left {
                sidebarColumn(
                    width: geometry.sidebarReservationWidth,
                    isPhysicalLeading: true,
                    native: native
                )
                contentColumn(geometry: geometry, native: native)
            } else {
                contentColumn(geometry: geometry, native: native)
                sidebarColumn(
                    width: geometry.sidebarReservationWidth,
                    isPhysicalLeading: false,
                    native: native
                )
            }
        }
    }

    /// Brand anchored over the sidebar column. The fixed-width frame matches
    /// the body's sidebar column width so a window resize keeps the brand
    /// aligned with the column beneath it.
    ///
    /// The wordmark only appears when the sidebar is wide enough to clear
    /// traffic lights and fit the label. Narrow modes keep the titlebar quiet
    /// instead of clipping the brand into the content column.
    private func sidebarColumn(
        width: CGFloat,
        isPhysicalLeading: Bool,
        native: NativeTitlebarGeometry
    ) -> some View {
        HStack(spacing: 0) {
            if layoutPolicy.titlebarLockupAlignment == .trailing {
                Spacer(minLength: 0)
                titleLockup(width: width, native: native)
            } else {
                titleLockup(width: width, native: native)
                Spacer(minLength: 0)
            }
        }
        .padding(
            .leading,
            isPhysicalLeading
                ? native.leadingInset
                : 10
        )
        .padding(.trailing, layoutPolicy.titlebarLockupOuterPadding)
        .frame(
            width: width,
            alignment: layoutPolicy.titlebarLockupAlignment == .trailing ? .trailing : .leading
        )
        .frame(maxHeight: .infinity)
        .overlay(alignment: sidebarPosition == .left ? .trailing : .leading) {
            if case .persistent = hostPresentation.mode {
                Rectangle()
                    .fill(Color(nsColor: .separatorColor))
                    .frame(width: 1)
                    .offset(x: sidebarPosition == .left ? 1 : -1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder
    private func titleLockup(width: CGFloat, native: NativeTitlebarGeometry) -> some View {
        if width >= AppTitlebarMetrics.brandWithTextMinimumWidth(leadingInset: native.leadingInset) {
            Brandmark()
                .allowsHitTesting(false)
        } else if width >= AppTitlebarMetrics.brandIconMinimumWidth(leadingInset: native.leadingInset) {
            Brandmark(showsText: false)
                .allowsHitTesting(false)
        }
    }

    /// Workspace cluster anchored to the start of the content pane (i.e. the
    /// right side of the sidebar/content divider). Folder icon + title sit
    /// left-aligned here; the wide remaining space stays
    /// draggable via the `WindowDragGesture` on the outer `HStack`'s
    /// background — do NOT attach a tap/click handler to this column without
    /// considering that it would compete with the underlying drag.
    private func contentColumn(geometry: AppTitlebarLayoutGeometry, native: NativeTitlebarGeometry) -> some View {
        HStack(spacing: 0) {
            if let session {
                // Scoped to the cluster so a spinner frame doesn't re-run the
                // geometry reader, the brand lockup, or the window-drag
                // background alongside it.
                LiveTitleScope(sessionID: session.id, reads: .workspaceTitle) { liveTitles in
                    workspaceCluster(session, title: liveTitles.workspaceTitle(for: session))
                }
            } else {
                Text("no workspace")
                    .awFont(AwFont.Mono.meta)
                    .foregroundStyle(Color.aw.text3)
                    .allowsHitTesting(false)
            }

            Spacer(minLength: 12)
        }
        .padding(
            .leading,
            sidebarPosition == .left ? geometry.workgroupBoundary - geometry.sidebarReservationWidth : 10
        )
        .padding(.leading, sidebarPosition == .right ? native.leadingInset : 0)
        .padding(
            .trailing,
            sidebarPosition == .right
                ? geometry.titlebarWidth - geometry.sidebarReservationWidth - geometry.workgroupBoundary
                : 10
        )
    }

    private func beginEditingTitle(_ session: TerminalSession) {
        // Seed empty for an auto-derived (directory-based) title so the
        // placeholder shows instead of text nobody actually typed — only a
        // title the user set themselves is worth pre-filling (mirrors
        // `PaneTitleBarView.beginEditing`, #220).
        titleDraft = session.isTitleUserEdited ? session.title : ""
        isEditingTitle = true
    }

    private func commitTitle(for session: TerminalSession, current: String) {
        // Guard so the focus-loss `onChange` and ⏎ can't double-commit: the
        // first to fire flips the flag and the rest no-op.
        guard isEditingTitle else { return }
        defer { isEditingTitle = false }
        // `current` is the DISPLAYED title, not `session.title`. Unlike the
        // pane bar, `.noChange` here does not require a user-edited title — so
        // against a stale struct, typing exactly what the titlebar shows would
        // resolve to "no change" and silently drop the user's request to pin
        // that name, leaving the workspace still tracking its terminal.
        switch WorkspaceTitleCommit.resolveWorkspaceTitleCommit(
            input: titleDraft,
            current: current
        ) {
        case let .rename(title):
            sessionStore.renameSession(id: session.id, title: title)
        case .noChange:
            break
        }
    }

    @ViewBuilder
    private func workspaceCluster(_ session: TerminalSession, title: String) -> some View {
        let cluster = clusterBody(session, title: title)
        // `.combine` while idle flattens folder icon + label into one
        // VoiceOver stop; while editing that same flattening would swallow the
        // live TextField into the element, leaving nothing focusable and the
        // label frozen to the pre-edit title (mirrors PaneTitleBarView's
        // `.contain`, which documents the same trap).
        if isEditingTitle {
            cluster
                .accessibilityElement(children: .contain)
                .accessibilityAction(named: "Rename Workspace") {
                    beginEditingTitle(session)
                }
        } else {
            cluster
                .help("Drag to move window · double-click to rename")
                .accessibilityElement(children: .combine)
                .accessibilityLabel(title)
                // Double-click is pointer-only; expose the same rename as a
                // named action so assistive-tech users reach it too (mirrors
                // the sidebar tile).
                .accessibilityAction(named: "Rename Workspace") {
                    beginEditingTitle(session)
                }
        }
    }

    private func clusterBody(_ session: TerminalSession, title: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "folder.fill")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.aw.accent(accentResolver.accent))
                .accessibilityHidden(true)

            if isEditingTitle {
                TextField("Workspace name", text: $titleDraft)
                    .textFieldStyle(.plain)
                    .awFont(AwFont.UI.label)
                    .foregroundStyle(Color.aw.text)
                    .focused($isTitleFieldFocused)
                    .lineLimit(1)
                    // A content-sized field jitters wider on every keystroke;
                    // the cap keeps it from reaching for the window edge.
                    .frame(minWidth: 160, idealWidth: 280, maxWidth: 420)
                    .onSubmit { commitTitle(for: session, current: title) }
                    .onExitCommand { isEditingTitle = false }
                    // Clicking away commits rather than stranding the titlebar
                    // in edit mode with the window-drag handle suppressed.
                    // `commitTitle` guards on `isEditingTitle`, so the focus loss
                    // that ⏎/esc themselves cause cannot double-fire.
                    .onChange(of: isTitleFieldFocused) { _, focused in
                        guard !focused else { return }
                        if isSuppressingTitleBlurCommit {
                            isSuppressingTitleBlurCommit = false
                            return
                        }
                        commitTitle(for: session, current: title)
                    }
                    .onAppear {
                        // `@FocusState` won't re-fire (won't re-run AppKit's
                        // `makeFirstResponder`) if it already reads `true` —
                        // e.g. a prior edit's teardown hasn't propagated the
                        // reset yet when this field reappears. Force a
                        // genuine false→true edge, the same fix already
                        // proven for the sidebar search field
                        // (`SidebarView.focusRequestID` handler) — otherwise
                        // the field renders but keystrokes keep going to the
                        // terminal surface (#220).
                        if isTitleFieldFocused {
                            isSuppressingTitleBlurCommit = true
                            isTitleFieldFocused = false
                        }
                        DispatchQueue.main.async {
                            isTitleFieldFocused = true
                            // Select-all only makes sense when there's
                            // pre-filled text to overtype (a user-set title —
                            // an auto-derived title now seeds empty, so
                            // there's nothing to select in the common case).
                            // Matching Finder/Xcode rename. Deferred again:
                            // the field editor isn't first responder until
                            // after SwiftUI installs focus from this pass.
                            guard session.isTitleUserEdited else { return }
                            DispatchQueue.main.async {
                                guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView else {
                                    return
                                }
                                editor.selectAll(nil)
                            }
                        }
                    }
            } else {
                Text(title)
                    .awFont(AwFont.UI.label)
                    .foregroundStyle(Color.aw.text)
                    .lineLimit(1)
            }
        }
        // A tightly-scoped AppKit overlay owns the cluster's mouse events: a
        // stationary double-click renames, a press-drag moves the window. The
        // whole titlebar was `.allowsHitTesting(false)` so clicks fell through
        // to the sibling `WindowDragGesture` layer; forwarding the drag with
        // `performDrag(with:)` preserves that window-move behavior on the name
        // itself while capturing only the double-click (INT-720). SwiftUI
        // gesture arbitration between `WindowDragGesture` and a double-tap is
        // not a documented contract, so an explicit `clickCount` branch is used
        // instead — same disambiguation the pane title bar's drag source makes.
        .overlay {
            // Suppressed while editing so the TextField keeps first responder —
            // the handle is the hit-test winner and would otherwise swallow
            // clicks meant for the field (same gating as PaneTitleBarView).
            if !isEditingTitle {
                WindowDragRenameHandle(onDoubleClick: { beginEditingTitle(session) })
                    // Fill the cluster: an NSViewRepresentable in an `.overlay` can
                    // otherwise collapse to its (zero) intrinsic size, leaving the
                    // name non-interactive (the proven PaneTitleBarView placement).
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityHidden(true)
            }
        }
    }
}
