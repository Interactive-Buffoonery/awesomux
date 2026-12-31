import AppKit
import AwesoMuxConfig
import DesignSystem
import SwiftUI

// MARK: - Steps

enum SetupWizardStep: Hashable, CaseIterable {
    case welcome
    case appearance
    case sidebar
    case agents
    case ready

    /// The welcome step only asks whether to keep a Ghostty background, so it
    /// exists only when there is a Ghostty config to keep.
    static func steps(hasGhosttyConfig: Bool) -> [SetupWizardStep] {
        hasGhosttyConfig ? allCases : allCases.filter { $0 != .welcome }
    }
}

// MARK: - Panel root

/// Panel root. Reads `currentStep` inside a `body` so Observation tracks it.
/// It must stay a bare pass-through: the controller sizes the panel by
/// measuring `SetupWizardPage` for the current step directly.
struct SetupWizardView: View {
    let controller: FirstRunTourController
    let store: AppSettingsStore

    var body: some View {
        SetupWizardPage(
            controller: controller,
            store: store,
            step: controller.currentStep,
            presentationToken: controller.presentationToken)
    }
}

// MARK: - Page

struct SetupWizardPage: View {
    let controller: FirstRunTourController
    let store: AppSettingsStore
    let step: SetupWizardStep
    var presentationToken = 0
    /// Lays content out at its natural height, without the scroll view the
    /// live panel uses once the panel is capped to the screen.
    var isMeasuring = false

    /// Fixed so a step's height is the only thing that changes between steps.
    static let width: CGFloat = 460

    @Environment(\.awAccent) private var accentResolver
    @AccessibilityFocusState private var stepFocused: Bool
    @State private var browserSetupPresented = false

    private var steps: [SetupWizardStep] { controller.steps }
    private var index: Int { steps.firstIndex(of: step) ?? 0 }
    private var isFirstStep: Bool { index == 0 }
    private var isLastStep: Bool { index >= steps.count - 1 }

    private var stepLabel: String {
        String(
            localized: "Step \(index + 1) of \(steps.count)",
            comment: "Welcome tour step indicator. First argument is the current step, second is the total.")
    }

    // Focus rings draw outside their control; this inset keeps them inside the
    // scroll view's clip. The outer padding gives the same amount back.
    private static let focusInset: CGFloat = 3

    var body: some View {
        VStack(alignment: .leading, spacing: AwSpacing.sectionGap - Self.focusInset) {
            if isMeasuring {
                content
            } else {
                ScrollView {
                    content
                }
                // A new step or a reopen starts at the top, not at the last
                // scroll offset.
                .id([AnyHashable(step), presentationToken])
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(controller.isHeightCapped ? .automatic : .never)
            }
            footer
                .padding([.horizontal, .bottom], Self.focusInset)
        }
        .padding(AwSpacing.panelPadding - Self.focusInset)
        // Vertical traffic-light clearance: the panel shows standard window
        // buttons and the content starts at the top edge.
        .padding(.top, AwSpacing.titlebar - AwSpacing.panelPadding)
        .frame(width: Self.width, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: AwRadius.window)
                .fill(Color.awesoMux.surface.window)
                .awShadow(.sheet, rendering: .composited)
        }
        .clipShape(RoundedRectangle(cornerRadius: AwRadius.window))
        .overlay {
            RoundedRectangle(cornerRadius: AwRadius.window)
                .stroke(Color.awesoMux.border2, lineWidth: 0.5)
        }
        // Unlabelled container: the panel title already names the window.
        .accessibilityElement(children: .contain)
        // The panel and page outlive both presentation and page turns, so
        // focus is driven by both values rather than a one-shot flag.
        .onChange(of: [presentationToken, index], initial: true) { _, _ in
            focusStep()
        }
    }

    private var content: some View {
        stepContent
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Self.focusInset)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(stepLabel)
            .accessibilityFocused($stepFocused)
            .onGeometryChange(
                for: CGFloat.self, of: { $0.size.height },
                action: { _ in
                    guard !isMeasuring else { return }
                    controller.fitPanelToCurrentStep()
                })
    }

    @ViewBuilder
    private var stepContent: some View {
        switch step {
        case .welcome:
            SetupWizardWelcomeStep(store: store)
        case .appearance:
            SetupWizardAppearanceStep(
                store: store,
                hasGhosttyConfig: controller.hasGhosttyConfig,
                offersInitialTerminalTheme: controller.offersInitialTerminalTheme)
        case .sidebar:
            SetupWizardSidebarStep(store: store)
        case .agents:
            if let agents = controller.agents {
                SetupWizardAgentsStep(
                    store: store,
                    agents: agents,
                    notifications: controller.notificationAuthorization,
                    isMeasuring: isMeasuring,
                    presentationToken: presentationToken,
                    requestNotifications: { controller.requestNotifications() })
            }
        case .ready:
            SetupWizardReadyStep(store: store)
            if let model = controller.browserSettings, model.status != .enabled {
                Button {
                    browserSetupPresented = true
                } label: {
                    Label(
                        String(localized: "Set Up Terminal Browser…", comment: "Optional final setup wizard action"), systemImage: "globe")
                }
                .awButtonStyle(.ghost)
                .sheet(isPresented: $browserSetupPresented) {
                    TerminalBrowserSetupSheet(
                        model: model,
                        cancel: { browserSetupPresented = false },
                        enabled: { browserSetupPresented = false }
                    )
                    .environment(store)
                }
            }
        }
    }

    /// Cleared first so a re-focus is a real transition, then deferred a turn
    /// so the element exists in the accessibility tree before focus lands.
    private func focusStep() {
        guard !isMeasuring else { return }
        stepFocused = false
        Task { @MainActor in
            await Task.yield()
            stepFocused = true
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            // Large text sizes drop the label first; the buttons never shrink.
            ViewThatFits(in: .horizontal) {
                stepIndicator(showsLabel: true)
                stepIndicator(showsLabel: false)
            }

            Spacer(minLength: 12)

            // Nothing to skip on the last step: Skip and the primary button
            // would both end the wizard.
            if !isLastStep {
                Button(String(localized: "Skip", comment: "Welcome tour button dismissing the tour")) {
                    controller.dismissByUser()
                }
                .awButtonStyle(.link)
            }

            // Shown disabled on the first step so the buttons beside it hold still.
            Button(String(localized: "Back", comment: "Welcome tour button returning to the previous beat")) {
                controller.retreat()
            }
            .awButtonStyle(.ghost)
            .disabled(isFirstStep)

            Button(
                isLastStep
                    ? String(
                        localized: "Create first workspace",
                        comment: "Setup wizard button on the last step that closes the wizard and creates a workspace")
                    : String(localized: "Continue", comment: "Setup wizard button advancing to the next step")
            ) {
                if isLastStep { controller.createFirstWorkspace() } else { controller.advance() }
            }
            .awButtonStyle(.primary)
            .keyboardShortcut(.defaultAction)
        }
    }

    /// The text carries the position; the active dot is also wider, so the
    /// label-less large-text footer does not rely on colour (WCAG 1.4.1).
    private func stepIndicator(showsLabel: Bool) -> some View {
        HStack(spacing: 6) {
            HStack(spacing: 5) {
                ForEach(steps.indices, id: \.self) { dot in
                    Capsule()
                        .fill(dot == index ? Color.awesoMux.accentOnChrome(accentResolver.accent) : Color.awesoMux.textFaint)
                        .frame(width: dot == index ? 12 : 5, height: 5)
                }
            }

            if showsLabel {
                Text(stepLabel)
                    .awFont(AwFont.Mono.meta)
                    // Primary text: `text2` is under 4.5:1 on the Latte window.
                    .foregroundStyle(Color.awesoMux.text)
                    .fixedSize()
            }
        }
        // The step group already announces "Step N of M".
        .accessibilityHidden(true)
    }
}

private struct SetupWizardReadyStep: View {
    let store: AppSettingsStore

    private struct Row: Identifiable {
        let action: String
        let visible: String
        let spoken: String
        var id: String { action }
    }

    private var rows: [Row] {
        let keyboard = store.keyboard.value
        func row(_ binding: KeyBinding) -> Row {
            let resolved = KeyboardShortcutCatalog.resolved(binding, keyboard: keyboard)
            return Row(action: resolved.action, visible: resolved.displaySymbol, spoken: resolved.spokenForm)
        }
        let jumps = KeyboardShortcutCatalog.resolved(KeyboardShortcutCatalog.jumpWorkspaces, keyboard: keyboard)
        var result = [
            row(KeyboardShortcutCatalog.newWorkspace),
            row(KeyboardShortcutCatalog.splitRight),
            row(KeyboardShortcutCatalog.toggleCommandPalette),
        ]
        if jumps.map(\.displaySymbol) == KeyboardShortcutCatalog.jumpWorkspaces.map(\.displaySymbol),
            let first = jumps.first, let last = jumps.last
        {
            result.append(
                Row(
                    action: String(
                        localized: "Jump to Workspace", comment: "Setup wizard shortcut row for jumping to workspaces 1 to 9"),
                    visible: "\(first.displaySymbol)–\(last.keyDisplay)",
                    spoken: String(
                        localized: "\(first.spokenForm) through \(last.spokenForm)",
                        comment: "Spoken range of the jump-to-workspace shortcuts, e.g. Command 1 through Command 9")))
        } else {
            result += jumps.enumerated().map { index, binding in
                Row(
                    action: String(
                        localized: "Jump to Workspace \(index + 1)",
                        comment: "Setup wizard shortcut row. The argument is the workspace position in the sidebar."),
                    visible: binding.displaySymbol,
                    spoken: binding.spokenForm)
            }
        }
        result += [
            row(KeyboardShortcutCatalog.toggleFloatingPanel),
            row(KeyboardShortcutCatalog.togglePopUpTerminal),
            row(KeyboardShortcutCatalog.showKeyboardCheatsheet),
        ]
        return result
    }

    var body: some View {
        let keyboard = store.keyboard.value
        let palette = KeyboardShortcutCatalog.resolved(KeyboardShortcutCatalog.toggleCommandPalette, keyboard: keyboard)
        let cheatsheet = KeyboardShortcutCatalog.resolved(
            KeyboardShortcutCatalog.showKeyboardCheatsheet, keyboard: keyboard)

        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 10) {
                WizardKicker(text: String(localized: "Your shortcuts", comment: "Setup wizard heading for the shortcut list"))
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { offset, row in
                        WizardRow(isFirst: offset == 0) {
                            HStack(spacing: 12) {
                                WizardLabel(title: row.action)
                                KBD(row.visible)
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(row.action), \(row.spoken)")
                        }
                    }
                }
            }

            WizardBeat(
                heading: String(
                    localized: "where everything else lives", comment: "Welcome tour heading for the closing beat"),
                visible: String(
                    localized:
                        "Find commands with \(palette.displaySymbol), or open the keyboard cheatsheet with \(cheatsheet.displaySymbol). The ? button in the sidebar footer brings this tour back.",
                    comment:
                        "Setup wizard closing step. Arguments are the command-palette and cheatsheet shortcuts as symbols."),
                spoken: String(
                    localized:
                        "Find commands with \(palette.spokenForm), or open the keyboard cheatsheet with \(cheatsheet.spokenForm). The question mark button in the sidebar footer brings this tour back.",
                    comment: "Spoken form of the setup wizard closing step. Arguments are those two shortcuts spelled out."))

            // Tighter below: the goose's first row is mostly empty space, so
            // this reads as the same gap as above the dots.
            VStack(alignment: .leading, spacing: 8) {
                WizardDotsDivider()

                HStack(spacing: 10) {
                    DaveMark(isSmall: true)
                    Text(
                        String(
                            localized: "Go build something awesome…ux. (I'm an AI Goose, I did my best, sorry.) — D.A.V.E.",
                            comment: "Setup wizard sign-off; D.A.V.E. is the mascot.")
                    )
                    .awFont(AwFont.Mono.meta)
                    .foregroundStyle(Color.awesoMux.railText)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
