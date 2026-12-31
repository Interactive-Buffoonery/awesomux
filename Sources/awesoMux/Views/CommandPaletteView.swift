import AppKit
import Carbon.HIToolbox
import DesignSystem
import SwiftUI

@MainActor
struct CommandPaletteView: View {
    @Bindable var presenter: PalettePresenter
    let focusState: CommandPaletteFocusState
    let onDismiss: () -> Void
    /// Posts a VoiceOver announcement against the palette panel. Routed through
    /// the controller (which owns the panel) because announcements posted to
    /// `NSApp.keyWindow` are dropped whenever the panel isn't the key window.
    let onAnnounce: (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var results: PaletteResults { presenter.currentResults }
    // Reuse the presenter's cached flatten rather than re-running `flatMap` on
    // every body eval / every row's accessibilityValue.
    private var flattenedResults: [PaletteResult] { presenter.flattenedResults }
    private var selectedResultID: String? { presenter.selectedResult?.id }
    private var resultAnnouncementKey: String? {
        // Key on the count too, so broadening/narrowing a query that keeps the
        // same top selection still re-announces (e.g. 5 → 12 results).
        let count = flattenedResults.count
        if let selectedResultID {
            return "\(count).\(selectedResultID)"
        }
        guard !results.query.isEmpty else {
            return nil
        }
        return "empty.\(results.query)"
    }

    private var indexedGroups: [IndexedPaletteResultGroup] {
        var nextIndex = 0
        return results.groups.map { group in
            let indexedResults = group.results.map { result in
                defer { nextIndex += 1 }
                return IndexedPaletteResult(index: nextIndex, result: result)
            }
            return IndexedPaletteResultGroup(group: group, results: indexedResults)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            searchHeader
            resultList
            footer
        }
        .palettePanelStyle(isKeyWindow: focusState.isKeyWindow)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Command Palette")
        .accessibilityHint("Type to search workspaces and actions. Press Escape to dismiss.")
        .onChange(of: resultAnnouncementKey) { _, _ in
            postResultStateAnnouncement()
        }
    }

    private var searchHeader: some View {
        HStack(spacing: 10) {
            modeBadge

            CommandPaletteSearchField(
                text: $presenter.query,
                onMoveSelection: { presenter.moveSelection(delta: $0) },
                onSubmit: { surface in
                    performSelectedResultAfterDismiss(surface: surface)
                },
                onDismiss: onDismiss
            )
            .frame(minHeight: AwSpacing.searchFieldHeight)
            .accessibilityLabel("Command palette search")
            .accessibilityHint("Type to search. Use Up and Down Arrow to choose a result, Return to open it, or Escape to dismiss.")

            KBD("esc")
                .accessibilityLabel("Escape")
        }
        .paletteHeaderStyle()
    }

    @ViewBuilder
    private var modeBadge: some View {
        switch results.mode {
        case .unified:
            Text("›")
                .awFont(AwFont.Mono.body).fontWeight(.bold)
                .foregroundStyle(Color.awesoMux.accent)
                .frame(width: 22)
                .accessibilityHidden(true)
        case .actionsOnly:
            Text("actions")
                .awFont(AwFont.Mono.kicker)
                .foregroundStyle(Color.awesoMux.accent)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.awesoMux.accent.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                .accessibilityLabel("Actions only mode")
        case .quickRun:
            Text("run")
                .awFont(AwFont.Mono.kicker)
                .foregroundStyle(Color.awesoMux.teal)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.awesoMux.teal.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                .accessibilityLabel("Quick run mode")
        }
    }

    private var resultList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if results.groups.isEmpty {
                        emptyState
                    } else {
                        resultGroups
                    }
                }
                .padding(.vertical, 6)
            }
            .onChange(of: selectedResultID) { _, id in
                guard let id else { return }
                if reduceMotion {
                    proxy.scrollTo(id, anchor: .center)
                } else {
                    withAnimation(.easeOut(duration: 0.12)) {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Command palette results")
    }

    private var resultGroups: some View {
        ForEach(indexedGroups) { indexedGroup in
            VStack(alignment: .leading, spacing: 0) {
                groupHeader(indexedGroup.group)

                ForEach(indexedGroup.results) { indexedResult in
                    Button {
                        presenter.select(index: indexedResult.index)
                        performAfterDismiss(indexedResult.result)
                    } label: {
                        CommandPaletteResultRow(
                            result: indexedResult.result,
                            isSelected: presenter.selectedIndex == indexedResult.index
                        )
                    }
                    .buttonStyle(.plain)
                    .id(indexedResult.id)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(accessibilityLabel(for: indexedResult.result))
                    .accessibilityValue("\(indexedResult.index + 1) of \(flattenedResults.count)")
                    .accessibilityAddTraits(presenter.selectedIndex == indexedResult.index ? .isSelected : [])
                    .accessibilityHint(accessibilityHint(for: indexedResult.result))
                }
            }
        }
    }
}

extension CommandPaletteView {
    private func groupHeader(_ group: PaletteResultGroup) -> some View {
        HStack(spacing: 6) {
            Text(group.title)
            Text("· \(group.results.count)")
                .foregroundStyle(Color.awesoMux.textFaint)
        }
        .awFont(AwFont.Mono.kicker)
        .foregroundStyle(Color.awesoMux.text3)
        .textCase(.uppercase)
        .padding(.horizontal, 16)
        .padding(.top, 9)
        .padding(.bottom, 4)
        .accessibilityAddTraits(.isHeader)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Text(results.query.isEmpty ? "Type to search workspaces and actions" : "No results")
                .awFont(AwFont.Interface.label)
                .foregroundStyle(Color.awesoMux.text2)

            HStack(spacing: 8) {
                KBD(">")
                Text("actions only")
                    .awFont(AwFont.Mono.meta)
                    .foregroundStyle(Color.awesoMux.text3)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Type the greater-than sign to filter to actions only")
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 72)
    }

    private var footer: some View {
        HStack(spacing: 14) {
            if results.mode == .quickRun {
                quickRunFooterHints
            } else {
                HStack(spacing: 14) {
                    KBD("↑↓")
                    Text("navigate")
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Up and Down arrow keys to navigate")

                HStack(spacing: 14) {
                    KBD("↵")
                    Text("open")
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Return key to open")
            }

            Spacer()
            Text("\(flattenedResults.count) results")
                .foregroundStyle(Color.awesoMux.textFaint)
                .accessibilityHidden(true)
        }
        .paletteFooterStyle()
    }

    private var quickRunFooterHints: some View {
        HStack(spacing: 14) {
            quickRunHint(symbol: "↵", title: "toast", surface: .toast)
            quickRunHint(symbol: "⌘↵", title: "panel", surface: .floatingPanel)
            quickRunHint(symbol: "⌘⇧↵", title: "tab", surface: .newTab)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "Quick run shortcuts. Return runs as toast. Command Return runs in the floating panel. Command Shift Return runs in a new tab.")
    }

    private func quickRunHint(
        symbol: String,
        title: String,
        surface: PaletteQuickRunCommitSurface
    ) -> some View {
        let isActive = focusState.quickRunCommitSurface == surface
        return HStack(spacing: 8) {
            KBD(symbol)
            Text(title)
        }
        .foregroundStyle(isActive ? Color.awesoMux.accent : Color.awesoMux.text3)
        .padding(.horizontal, isActive ? 8 : 0)
        .padding(.vertical, isActive ? 4 : 0)
        .background(isActive ? Color.awesoMux.accentSoft : Color.clear, in: RoundedRectangle(cornerRadius: 4))
    }

    private func accessibilityLabel(for result: PaletteResult) -> String {
        presenter.accessibilityAnnouncement(for: result)
    }

    private func accessibilityHint(for result: PaletteResult) -> String {
        switch result {
        case .quickRun:
            "Press Return to run as a toast, Command Return to run in the floating panel, or Command Shift Return to run in a new tab."
        default:
            ""
        }
    }

    private func postResultStateAnnouncement() {
        let count = flattenedResults.count
        let announcement: String
        if let selected = presenter.selectedResult {
            let countPrefix = "\(LocalizedPluralStrings.commandPaletteResults(count: count)). "
            announcement = countPrefix + presenter.accessibilityAnnouncement(for: selected)
        } else if !results.query.isEmpty {
            announcement = "No command palette results"
        } else {
            return
        }
        onAnnounce(announcement)
    }

    private func performSelectedResultAfterDismiss(surface: PaletteQuickRunCommitSurface = .toast) {
        guard let result = presenter.selectedResult else {
            return
        }
        performAfterDismiss(result, surface: surface)
    }

    private func performAfterDismiss(_ result: PaletteResult, surface: PaletteQuickRunCommitSurface = .toast) {
        guard presenter.canPerform(result) else {
            return
        }
        onDismiss()
        DispatchQueue.main.async {
            presenter.perform(result, surface: surface)
        }
    }
}
