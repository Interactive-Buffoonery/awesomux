import AwesoMuxConfig
import AwesoMuxCore
import AppKit
import DesignSystem
import SwiftUI

@MainActor
final class EmptyWorkspaceInitialFocusRequest {
    private(set) var isConsumed = false
    fileprivate let applicationIsActive: () -> Bool
    // The welcome tour owns VoiceOver focus while it's up: an auto-presented
    // tour and this one-shot request otherwise compete for focus and one
    // silently loses. Closes over the live controller, not a snapshot value,
    // so dismissal restores normal behavior without re-constructing this.
    fileprivate let isFirstRunTourVisible: () -> Bool
    private var isTransferPending = false
    private weak var focusedButton: EmptyWorkspacePrimaryActionFocusButton?

    init(
        applicationIsActive: @escaping () -> Bool = { NSApp.isActive },
        isFirstRunTourVisible: @escaping () -> Bool = { false }
    ) {
        self.applicationIsActive = applicationIsActive
        self.isFirstRunTourVisible = isFirstRunTourVisible
    }

    fileprivate func consume(
        byFocusing button: EmptyWorkspacePrimaryActionFocusButton
    ) -> Bool {
        guard shouldAttemptFocus(for: button),
            button.isReadyForInitialAccessibilityFocus
        else {
            return false
        }
        let previousFocusedButton = focusedButton
        button.setAccessibilityFocused(true)
        guard button.isAccessibilityFocused() else { return false }
        if previousFocusedButton !== button {
            previousFocusedButton?.setAccessibilityFocused(false)
        }
        focusedButton = button
        isConsumed = true
        isTransferPending = false
        return true
    }

    fileprivate func shouldAttemptFocus(
        for button: EmptyWorkspacePrimaryActionFocusButton
    ) -> Bool {
        if !isConsumed || isTransferPending { return true }
        return focusedButton !== button
            && focusedButton?.isAccessibilityFocused() == true
    }

    fileprivate func transferFocus(
        from retiringButton: EmptyWorkspacePrimaryActionFocusButton,
        in root: NSView?
    ) {
        guard isConsumed, retiringButton.isAccessibilityFocused() else { return }
        isTransferPending = true
        DispatchQueue.main.async { [weak self, weak root, weak retiringButton] in
            guard let self, let root else { return }
            root.layoutSubtreeIfNeeded()
            guard
                let replacement = EmptyWorkspaceAccessibilityFocusHandoff.target(in: root)
                    as? EmptyWorkspacePrimaryActionFocusButton,
                replacement !== retiringButton
            else { return }
            _ = self.consume(byFocusing: replacement)
        }
    }
}

@MainActor
struct EmptyWorkspacePrimaryActionFocusTarget: NSViewRepresentable {
    let initialAccessibilityFocusRequest: EmptyWorkspaceInitialFocusRequest
    let onActivate: () -> Void

    func makeNSView(context: Context) -> EmptyWorkspacePrimaryActionFocusButton {
        let button = EmptyWorkspacePrimaryActionFocusButton()
        update(button)
        return button
    }

    func updateNSView(
        _ nsView: EmptyWorkspacePrimaryActionFocusButton,
        context: Context
    ) {
        update(nsView)
    }

    static func dismantleNSView(
        _ nsView: EmptyWorkspacePrimaryActionFocusButton,
        coordinator: Void
    ) {
        nsView.dismantle()
    }

    private func update(_ button: EmptyWorkspacePrimaryActionFocusButton) {
        button.update(
            onActivate: onActivate,
            initialAccessibilityFocusRequest: initialAccessibilityFocusRequest)
    }
}

@MainActor
final class EmptyWorkspacePrimaryActionFocusButton: NSButton {
    @MainActor
    private final class ActionDispatcher: NSResponder {
        weak var owner: EmptyWorkspacePrimaryActionFocusButton?
        nonisolated(unsafe) private var advertisesAction = true

        init(owner: EmptyWorkspacePrimaryActionFocusButton) {
            self.owner = owner
            super.init()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        nonisolated override func responds(to aSelector: Selector!) -> Bool {
            if aSelector == #selector(performAction(_:)) {
                return advertisesAction
            }
            return super.responds(to: aSelector)
        }

        @objc func performAction(_ sender: Any?) {
            _ = owner?.performActivation()
        }

        func invalidate() {
            advertisesAction = false
            owner = nil
        }
    }

    var onActivate: (() -> Void)? {
        didSet { synchronizeActionDispatch() }
    }
    var initialAccessibilityFocusRequest: EmptyWorkspaceInitialFocusRequest? {
        didSet { scheduleInitialAccessibilityFocusIfNeeded() }
    }

    private var accessibilityFocused = false
    private var isRetired = false
    private var actionDispatcher: ActionDispatcher?
    private var focusAttemptIsScheduled = false
    private var readinessObservers: [NSObjectProtocol] = []

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
    override var isEnabled: Bool {
        didSet { synchronizeActionDispatch() }
    }

    init() {
        super.init(frame: .zero)
        isBordered = false
        isTransparent = true
        refusesFirstResponder = false
        focusRingType = .exterior
        setButtonType(.momentaryPushIn)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        let accessibilityLabel = String(
            localized: "New Workspace",
            comment: "Empty workspace primary action label.")
        let accessibilityHelp = String(
            localized: "Create a new workspace",
            comment: "Empty workspace primary action help and tooltip.")
        setAccessibilityLabel(accessibilityLabel)
        setAccessibilityHelp(accessibilityHelp)
        setAccessibilityIdentifier(
            EmptyWorkspaceAccessibilityFocusHandoff.targetIdentifier)
        toolTip = accessibilityHelp
        synchronizeActionDispatch()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeWindowReadiness()
        scheduleInitialAccessibilityFocusIfNeeded()
    }

    override func layout() {
        super.layout()
        scheduleInitialAccessibilityFocusIfNeeded()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        scheduleInitialAccessibilityFocusIfNeeded()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    /// Corner radius of the focus-ring mask.
    ///
    /// This button is invisible: it is the AppKit focus proxy layered over a
    /// SwiftUI `.borderedProminent` button, sized and positioned to match it
    /// exactly. AppKit still needs to be told the shape, because a button cell
    /// masks its focus ring with a plain rectangle — full width, inset 4pt top
    /// and bottom, square corners — so an exterior ring came out as a hard
    /// rectangle around a rounded control.
    ///
    /// Measured off the rendered button on macOS 15: the bezel's corner arc
    /// spans about 4.5pt. Staying a touch under the bezel's own radius is the
    /// safe side of the error — the ring is stroked outside the mask, so a
    /// tighter corner only rounds it slightly more than the control, while a
    /// wider one starts pulling the ring's corners in over the bezel.
    private static let focusRingCornerRadius: CGFloat = 5

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(
            roundedRect: bounds,
            xRadius: Self.focusRingCornerRadius,
            yRadius: Self.focusRingCornerRadius
        ).fill()
    }

    func update(
        onActivate: @escaping () -> Void,
        initialAccessibilityFocusRequest: EmptyWorkspaceInitialFocusRequest
    ) {
        guard !isRetired else { return }
        self.onActivate = onActivate
        self.initialAccessibilityFocusRequest = initialAccessibilityFocusRequest
    }

    override func setAccessibilityFocused(_ accessibilityFocused: Bool) {
        guard !isRetired || !accessibilityFocused else {
            self.accessibilityFocused = false
            return
        }
        if accessibilityFocused {
            guard let window, window.isVisible, window.isKeyWindow else {
                self.accessibilityFocused = false
                return
            }
        }
        self.accessibilityFocused = accessibilityFocused
        if accessibilityFocused {
            NSAccessibility.post(element: self, notification: .focusedUIElementChanged)
        }
    }

    override func isAccessibilityFocused() -> Bool {
        !isRetired && accessibilityFocused
    }

    override func accessibilityPerformPress() -> Bool {
        performActivation()
    }

    override func tryToPerform(_ action: Selector, with object: Any?) -> Bool {
        if action == #selector(ActionDispatcher.performAction(_:)) {
            return performActivation()
        }
        return super.tryToPerform(action, with: object)
    }

    @discardableResult
    private func performActivation() -> Bool {
        guard isActionable, let onActivate else { return false }
        onActivate()
        return true
    }

    private var isActionable: Bool {
        !isRetired && isEnabled && onActivate != nil
    }

    private func synchronizeActionDispatch() {
        guard isActionable else {
            target = nil
            action = nil
            actionDispatcher?.invalidate()
            actionDispatcher = nil
            return
        }
        let dispatcher = actionDispatcher ?? ActionDispatcher(owner: self)
        dispatcher.owner = self
        actionDispatcher = dispatcher
        target = dispatcher
        action = #selector(ActionDispatcher.performAction(_:))
    }

    func dismantle() {
        let focusRequest = initialAccessibilityFocusRequest
        focusRequest?.transferFocus(from: self, in: window?.contentView)
        isRetired = true
        onActivate = nil
        initialAccessibilityFocusRequest = nil
        stopObservingWindowReadiness()
        accessibilityFocused = false
        synchronizeActionDispatch()
    }

    fileprivate var isReadyForInitialAccessibilityFocus: Bool {
        guard
            let initialAccessibilityFocusRequest,
            !isRetired,
            initialAccessibilityFocusRequest.applicationIsActive(),
            !initialAccessibilityFocusRequest.isFirstRunTourVisible(),
            let window,
            window.isVisible,
            window.isKeyWindow,
            window.occlusionState.contains(.visible),
            let root = window.contentView,
            let target = EmptyWorkspaceAccessibilityFocusHandoff.target(in: root)
        else { return false }
        return (target as AnyObject) === self
    }

    private func observeWindowReadiness() {
        stopObservingWindowReadiness()
        guard let window else { return }
        readinessObservers = [
            observeReadinessTransition(
                NSApplication.didBecomeActiveNotification,
                object: NSApp),
            observeReadinessTransition(
                NSWindow.didBecomeKeyNotification,
                object: window),
            observeReadinessTransition(
                NSWindow.didChangeOcclusionStateNotification,
                object: window),
            observeReadinessTransition(
                NSWindow.didResizeNotification,
                object: window),
            observeReadinessTransition(
                .awEmptyWorkspaceRestoreInitialFocus,
                object: NSApp),
        ]
    }

    private func observeReadinessTransition(
        _ name: Notification.Name,
        object: AnyObject
    ) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(
            forName: name,
            object: object,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleInitialAccessibilityFocusIfNeeded(
                    recheckVisibleTargetAfterLayout: true)
            }
        }
    }

    private func stopObservingWindowReadiness() {
        for observer in readinessObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        readinessObservers.removeAll()
    }

    private func scheduleInitialAccessibilityFocusIfNeeded(
        recheckVisibleTargetAfterLayout: Bool = false
    ) {
        guard let initialAccessibilityFocusRequest,
            !focusAttemptIsScheduled
        else { return }
        if !recheckVisibleTargetAfterLayout {
            guard initialAccessibilityFocusRequest.shouldAttemptFocus(for: self) else { return }
        }
        focusAttemptIsScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.focusAttemptIsScheduled = false
            guard let root = self.window?.contentView else { return }
            root.layoutSubtreeIfNeeded()
            guard
                let visibleTarget = EmptyWorkspaceAccessibilityFocusHandoff.target(in: root)
                    as? EmptyWorkspacePrimaryActionFocusButton
            else { return }
            _ = self.initialAccessibilityFocusRequest?.consume(byFocusing: visibleTarget)
        }
    }
}
