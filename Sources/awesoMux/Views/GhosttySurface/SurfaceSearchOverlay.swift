import AwesoMuxCore
import AppKit
import DesignSystem
import SwiftUI

struct SurfaceSearchOverlay: View {
    let runtime: GhosttyRuntime
    let paneID: TerminalPane.ID

    @State private var surfaceView: GhosttySurfaceNSView?

    var body: some View {
        Group {
            if let surfaceView {
                SurfaceSearchBar(
                    surfaceView: surfaceView,
                    searchState: surfaceView.searchState
                )
            }
        }
        .task(id: runtime.surfaceCacheRevision) {
            surfaceView = runtime.cachedSurfaceView(for: paneID)
        }
        .onAppear {
            surfaceView = runtime.cachedSurfaceView(for: paneID)
        }
    }
}

private struct SurfaceSearchBar: View {
    let surfaceView: GhosttySurfaceNSView
    @Bindable var searchState: SurfaceSearchState

    var body: some View {
        // The binding's escaping getter runs outside `body`'s observation
        // scope. Read both values here to register the dependencies.
        let scrollbackDump = searchState.scrollbackDump
        let scrollbackDumpRevision = searchState.scrollbackDumpRevision
        return ZStack {
            // Show Scrollback (⇧⌘F) needs a mounted sheet host even when
            // Find is closed. Keep that host out of hit testing and the
            // accessibility tree so the terminal underneath stays usable.
            Color.clear
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            if searchState.isPresented {
                PaneSearchBar(
                    contentView: surfaceView, searchState: searchState,
                    updateNeedle: surfaceView.updateSearchNeedle,
                    navigate: surfaceView.navigateSearch, close: surfaceView.endSearch
                )
                .padding(.top, 10)
                .padding(.trailing, 14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
        }
        .sheet(
            isPresented: Binding(
                get: { scrollbackDump != nil },
                set: { isPresented in
                    if !isPresented {
                        surfaceView.dismissScrollbackDump()
                    }
                }
            ),
            onDismiss: {
                // Replays a queued managed-SSH offer at the app root only after a sheet
                // that genuinely presented closes.
                NotificationCenter.default.post(
                    name: .awesoMuxManagedSSHOfferReplayRequested,
                    object: nil
                )
            },
            content: {
                ScrollbackDumpSheet(
                    presentation: scrollbackDump ?? .loading,
                    revision: scrollbackDumpRevision,
                    onDismiss: { surfaceView.dismissScrollbackDump() }
                )
            })
    }
}

struct PaneSearchBar: View {
    let contentView: NSView
    @Bindable var searchState: SurfaceSearchState
    let updateNeedle: (String) -> Void
    let navigate: (SurfaceSearchNavigationDirection) -> Void
    let close: () -> Void
    var scope: String?
    var fieldFocusChanged: (Bool) -> Void = { _ in }
    var compact: Bool?

    @State private var matchAnnouncementWorkItem: DispatchWorkItem?
    @Environment(\.awAccent) private var accentResolver
    @FocusState private var isSearchFieldFocused: Bool

    private var accentColor: Color { Color.awesoMux.accent(accentResolver.accent) }
    private var accentSoftColor: Color { Color.awesoMux.accentSoft(accentResolver.accent) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            controls
            if let scope {
                Text(scope)
                    .awFont(AwFont.Mono.kbd)
                    .foregroundStyle(Color.awesoMux.text2)
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .background {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.awesoMux.surface.chrome.opacity(0.88))
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.awesoMux.border, lineWidth: 0.5)
        }
        .awShadow(.findBar)
        .onAppear {
            focusSearchField()
        }
        .onChange(of: searchState.focusRequestSerial) { _, _ in
            focusSearchField()
        }
        .onChange(of: searchState.matchSummary) { _, _ in
            scheduleSearchSummaryAnnouncement()
        }
        .onChange(of: isSearchFieldFocused) { _, focused in
            fieldFocusChanged(focused)
        }
        .onDisappear {
            fieldFocusChanged(false)
            matchAnnouncementWorkItem?.cancel()
            matchAnnouncementWorkItem = nil
        }
    }

    @ViewBuilder
    private var controls: some View {
        if let compact {
            let layout =
                compact
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 5))
                : AnyLayout(HStackLayout(spacing: 8))
            layout {
                if !compact { searchGlyph }
                searchField
                HStack(spacing: 8) {
                    matchCount
                    if compact {
                        Spacer(minLength: 0)
                    } else {
                        matchDivider
                    }
                    navigationButtons
                }
            }
        } else {
            HStack(spacing: 8) {
                searchGlyph
                searchField
                matchCount
                matchDivider
                navigationButtons
            }
        }
    }

    private var searchGlyph: some View {
        Image(systemName: "magnifyingglass")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(accentColor)
            .accessibilityHidden(true)
    }

    private var matchCount: some View {
        Text(searchState.matchCountText)
            .awFont(AwFont.Mono.kbd)
            .monospacedDigit()
            .foregroundStyle(Color.awesoMux.text3)
            .lineLimit(compact == true ? 1 : nil)
            .help(searchState.spokenSummary)
            .accessibilityLabel(searchState.spokenSummary)
    }

    private var matchDivider: some View {
        Divider()
            .frame(height: 18)
    }

    @ViewBuilder
    private var navigationButtons: some View {
        navButton(
            systemName: "chevron.up",
            help: String(localized: "Previous match"),
            action: { navigate(.previous) }
        )
        navButton(
            systemName: "chevron.down",
            help: String(localized: "Next match"),
            action: { navigate(.next) }
        )
        navButton(
            systemName: "xmark",
            help: String(localized: "Close find"),
            action: { close() }
        )
    }

    private var searchField: some View {
        TextField("Search", text: $searchState.needle)
            .textFieldStyle(.plain)
            .font(AwFont.mono(.terminal))
            .foregroundStyle(Color.awesoMux.text)
            .frame(maxWidth: compact == true ? .infinity : 200)
            .padding(.vertical, 5)
            .padding(.horizontal, 8)
            .background(Color.awesoMux.surface.elevated, in: RoundedRectangle(cornerRadius: 4))
            .overlay {
                RoundedRectangle(cornerRadius: 4)
                    .stroke(accentColor, lineWidth: 0.5)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 4)
                    .stroke(accentSoftColor, lineWidth: isSearchFieldFocused ? 2 : 0)
            }
            .focused($isSearchFieldFocused)
            .focusEffectDisabled()
            .onChange(of: searchState.needle) { _, newValue in
                updateNeedle(newValue)
                // Reschedule (not just cancel) past the settle window: the
                // work item reads state at fire time, so this speaks the new
                // query's result even when its total equals the old one and
                // no state change retriggers scheduling.
                scheduleSearchSummaryAnnouncement(
                    delay: SurfaceSearchMatchSummary.settlingDelay
                )
            }
            .onKeyPress(.return, phases: .down) { keyPress in
                navigate(keyPress.modifiers.contains(.shift) ? .previous : .next)
                return .handled
            }
            .onKeyPress(.escape) {
                if isSearchFieldFocused && !searchState.needle.isEmpty {
                    isSearchFieldFocused = false
                    contentView.window?.makeFirstResponder(contentView)
                    return .handled
                }
                close()
                return .handled
            }
            .onKeyPress(.upArrow) {
                navigate(.previous)
                return .handled
            }
            .onKeyPress(.downArrow) {
                navigate(.next)
                return .handled
            }
            .accessibilityLabel("Find")
            .accessibilityValue(
                searchState.needle.isEmpty ? "No search" : searchState.spokenSummary
            )
    }

    /// The pane's NSView is the window's first responder when ⌘F fires;
    /// claiming SwiftUI focus in the same runloop turn loses that race and
    /// leaves the field needing a manual click. Release AppKit focus to the
    /// window first, then claim on the next turn.
    private func focusSearchField() {
        guard !isSearchFieldFocused else { return }
        contentView.window?.makeFirstResponder(nil)
        DispatchQueue.main.async {
            guard searchState.isPresented, contentView.window != nil else { return }
            isSearchFieldFocused = true
        }
    }

    private func scheduleSearchSummaryAnnouncement(delay: TimeInterval? = nil) {
        matchAnnouncementWorkItem?.cancel()
        matchAnnouncementWorkItem = nil

        guard searchState.isPresented, !searchState.needle.isEmpty else {
            return
        }

        let workItem = DispatchWorkItem { [weak contentView, weak searchState] in
            guard let contentView,
                let searchState,
                searchState.isPresented,
                !searchState.needle.isEmpty,
                let window = contentView.window
            else {
                return
            }
            NSAccessibility.post(
                element: window,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: searchState.spokenSummary,
                    .priority: NSAccessibilityPriorityLevel.medium.rawValue,
                ]
            )
        }
        matchAnnouncementWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + (delay ?? searchState.matchSummary.announcementDelay),
            execute: workItem
        )
    }

    private func navButton(
        systemName: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.awesoMux.text3)
        .background(Color.clear, in: RoundedRectangle(cornerRadius: 4))
        .overlay {
            RoundedRectangle(cornerRadius: 4)
                .stroke(Color.awesoMux.border2, lineWidth: 0.5)
        }
        .help(help)
        .accessibilityLabel(help)
    }
}
