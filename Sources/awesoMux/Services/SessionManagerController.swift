import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import Observation
import SwiftUI

/// Floating-panel presenter for the Session Manager: a borderless-look `NSPanel`
/// hosting the SwiftUI panel, Esc / Cmd-W / click-away dismiss, and a11y
/// announcements posted against the panel element (announcements on a non-key
/// window are otherwise dropped).
///
/// Daemon polling is scoped to panel-open: `show` starts it, `dismiss` stops it.
/// The panel instance is kept alive across dismiss (orderOut, not close) so its
/// position survives a re-summon.
@MainActor
@Observable
final class SessionManagerController {
    @ObservationIgnored private var panel: FloatingSwiftUIPanelWindow?
    @ObservationIgnored private let focusState = SessionManagerFocusState()
    @ObservationIgnored private var isDismissing = false
    @ObservationIgnored private weak var model: SessionManagerModel?
    @ObservationIgnored private var onSelect: (TerminalSession.ID, TerminalPane.ID) -> Void = { _, _ in }
    @ObservationIgnored private var activationInFlight = false
    @ObservationIgnored private var activationTask: Task<Void, Never>?
    @ObservationIgnored private var activationToken: UUID?
    // Set by the app so this floating-panel root can carry the appearance
    // bridge (accent, glow, UI font, text scale). Without it the panel hosts a
    // detached SwiftUI tree that wouldn't scale with the text-size setting.
    @ObservationIgnored var appSettingsStore: AppSettingsStore?
    @ObservationIgnored var onConfigureAutoCleanup: () -> Void = {}
    @ObservationIgnored private let presentPanel: @MainActor (FloatingSwiftUIPanelWindow) -> Void

    private(set) var isVisible = false

    static let defaultSize = CGSize(width: 860, height: 600)
    private static let screenInset: CGFloat = 16

    init(
        presentPanel: @escaping @MainActor (FloatingSwiftUIPanelWindow) -> Void = { $0.presentAndFocus() }
    ) {
        self.presentPanel = presentPanel
    }

    func toggle(
        model: SessionManagerModel,
        relativeTo parentWindow: NSWindow?,
        onSelect: @escaping (TerminalSession.ID, TerminalPane.ID) -> Void
    ) {
        if isVisible {
            dismiss()
        } else {
            show(model: model, relativeTo: parentWindow, onSelect: onSelect)
        }
    }

    func show(
        model: SessionManagerModel,
        relativeTo parentWindow: NSWindow?,
        onSelect: @escaping (TerminalSession.ID, TerminalPane.ID) -> Void
    ) {
        self.model = model
        self.onSelect = onSelect
        // Inject the a11y announce sink so model snapshot diffs are spoken
        // against this panel (a non-key window's announcements are dropped).
        model.announce = { [weak self] message in
            self?.postAnnouncement(message)
        }

        let panel = panel ?? makePanel(model: model)
        self.panel = panel
        panel.hostSwiftUIContent(makeRootView(model: model))

        position(panel, relativeTo: parentWindow)
        presentPanel(panel)
        isVisible = true
        model.startPolling()
        postAnnouncement(introduction(for: model), priority: .high)
    }

    private func introduction(for model: SessionManagerModel) -> String {
        if let warning = model.refreshFailureMessage {
            if model.rows.isEmpty {
                return String(
                    localized: "Session Manager. \(warning) Press Escape to dismiss.",
                    comment: "VoiceOver introduction with a refresh warning when no sessions are available."
                )
            }
            return String(
                localized: "Session Manager. \(warning) Navigate to a session for available actions. Press Escape to dismiss.",
                comment: "VoiceOver introduction with a refresh warning while End Session is unavailable."
            )
        }
        return String(
            localized:
                "Session Manager. Background sessions grouped by lifecycle. Navigate to a session and activate Open, Restore, Recover, Pin, or End Session. Press Escape to dismiss.",
            comment: "VoiceOver introduction to the Session Manager and its available actions"
        )
    }

    func dismiss() {
        guard !isDismissing else { return }
        guard let panel else {
            focusState.isKeyWindow = false
            isVisible = false
            model?.stopPolling()
            return
        }
        isDismissing = true
        activationToken = nil
        activationTask?.cancel()
        if activationTask == nil {
            activationInFlight = false
            model?.setActivationState(id: nil, status: nil)
        }
        isVisible = false
        focusState.isKeyWindow = false
        model?.stopPolling()
        panel.orderOut(nil)
        isDismissing = false
    }

    func configureAutoCleanup() {
        dismiss()
        onConfigureAutoCleanup()
    }

    func hideIfKeyWindow() -> Bool {
        guard isVisible, focusState.isKeyWindow else { return false }
        dismiss()
        return true
    }

    @ViewBuilder
    private func makeRootView(model: SessionManagerModel) -> some View {
        let root = SessionManagerPanel(
            model: model,
            focusState: focusState,
            onActivate: { [weak self] row in
                self?.activate(row, model: model)
            },
            onConfigureAutoCleanup: { [weak self] in
                self?.configureAutoCleanup()
            }
        )
        if let appSettingsStore {
            root.appearanceBridge(appSettingsStore)
        } else {
            root
        }
    }

    private func activate(_ row: DaemonRow, model: SessionManagerModel) {
        guard !activationInFlight else { return }
        activationInFlight = true
        let action =
            row.primaryAction?.label
            ?? String(
                localized: "Opening session",
                comment: "Fallback Session Manager action while opening a session"
            )
        let pending = String(
            format: String(
                localized: "%1$@ %2$@…",
                comment: "Session Manager activation progress; action followed by the session name"
            ),
            action, row.label
        )
        model.setActivationState(id: row.id, status: pending)
        postAnnouncement(pending)
        let token = UUID()
        activationToken = token
        activationTask = Task { [weak self] in
            let result = await model.activate(row)
            guard let self else { return }
            let shouldPresentResult = activationToken == token
            activationTask = nil
            activationToken = nil
            activationInFlight = false
            guard shouldPresentResult else {
                model.setActivationState(id: nil, status: nil)
                return
            }
            switch result {
            case let .opened(sessionID, paneID):
                model.setActivationState(id: nil, status: nil)
                postAnnouncement(SessionManagerPrimaryAction.open.successLabel(for: row.label))
                onSelect(sessionID, paneID)
                dismiss()
            case let .restored(sessionID, paneID):
                model.setActivationState(id: nil, status: nil)
                postAnnouncement(SessionManagerPrimaryAction.restore.successLabel(for: row.label))
                onSelect(sessionID, paneID)
                dismiss()
            case let .recovered(sessionID, paneID):
                model.setActivationState(id: nil, status: nil)
                postAnnouncement(SessionManagerPrimaryAction.recover.successLabel(for: row.label))
                onSelect(sessionID, paneID)
                dismiss()
            case .unavailable:
                let message = String(
                    localized: "Session is no longer available.",
                    comment: "Session Manager activation failed because the daemon disappeared"
                )
                model.setActivationState(id: nil, status: message)
                postAnnouncement(message)
            case .changed:
                let message = String(
                    localized: "Session state changed. The list was refreshed.",
                    comment: "Session Manager activation stopped because the selected daemon changed"
                )
                model.setActivationState(id: nil, status: message)
                postAnnouncement(message)
            case .inventoryUnavailable:
                let message = String(
                    localized: "Couldn't verify the session. Try again.",
                    comment: "Session Manager could not verify the daemon before activation"
                )
                model.setActivationState(id: nil, status: message)
                postAnnouncement(message)
            }
        }
    }

    private func makePanel(model: SessionManagerModel) -> FloatingSwiftUIPanelWindow {
        let panel = FloatingSwiftUIPanelWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            backing: .buffered,
            defer: false
        )
        panel.hostSwiftUIContent(makeRootView(model: model))
        panel.title = "Session Manager"
        panel.setAccessibilityLabel("Session Manager")
        panel.showsStandardWindowButtons = true
        panel.onDismiss = { [weak self] in self?.dismiss() }
        panel.onKeyStateChanged = { [weak self] isKeyWindow in
            self?.focusState.isKeyWindow = isKeyWindow
        }
        panel.handlesKeyEvent = { [weak panel] event in
            if FloatingPanelEventPolicy.isDismissChord(
                type: event.type,
                keyCode: event.keyCode,
                isARepeat: event.isARepeat,
                modifiers: event.modifierFlags
            ) || FloatingPanelEventPolicy.isCloseChord(event) {
                panel?.onDismiss?()
                return true
            }

            if FloatingPanelEventPolicy.isGlobalWorkspaceJumpChord(event) {
                return true
            }

            return false
        }
        return panel
    }

    /// Center the panel over the anchor window, clamped to the visible frame so
    /// it stays on-screen on small displays / Split View.
    private func position(
        _ panel: FloatingSwiftUIPanelWindow,
        relativeTo anchorWindow: NSWindow?
    ) {
        let screenFrame = anchorWindow?.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
        guard let screenFrame else {
            panel.center()
            return
        }
        let inset = Self.screenInset
        let size = CGSize(
            width: min(Self.defaultSize.width, max(0, screenFrame.width - inset * 2)),
            height: min(Self.defaultSize.height, max(0, screenFrame.height - inset * 2))
        )
        panel.setFixedContentSize(size)

        let reference = anchorWindow?.frame ?? screenFrame
        let unclampedX = reference.midX - size.width / 2
        let unclampedY = reference.midY - size.height / 2
        let minX = screenFrame.minX + inset
        let maxX = max(minX, screenFrame.maxX - size.width - inset)
        let minY = screenFrame.minY + inset
        let maxY = max(minY, screenFrame.maxY - size.height - inset)
        panel.setFrameOrigin(CGPoint(
            x: min(max(unclampedX, minX), maxX),
            y: min(max(unclampedY, minY), maxY)
        ))
        panel.invalidateShadow()
    }

    private func postAnnouncement(
        _ message: String,
        priority: NSAccessibilityPriorityLevel = .medium
    ) {
        guard let panel else { return }
        NSAccessibility.post(
            element: panel,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: priority.rawValue
            ]
        )
    }
}

@MainActor
@Observable
final class SessionManagerFocusState {
    var isKeyWindow = false
}
