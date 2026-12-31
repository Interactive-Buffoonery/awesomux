import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import Observation
import SwiftUI
#if DEBUG
    import os
#endif

extension TerminalPanelController {
    func ensureWindows() {
        guard let store, let runtime, let settingsStore else { return }
        if panel == nil {
            preferredExpandedSize =
                sizeStore.load(bucket: currentSizeBucket())
                ?? PopUpTerminalLayout.defaultExpandedSize
            panel = makeExpandedPanel(store: store, runtime: runtime, settingsStore: settingsStore)
        }
        if mode.hasCornerTab, cornerTab == nil {
            cornerTab = makeCornerTab(store: store, settingsStore: settingsStore)
        }
        attachWindowsToParent()
        reanchorWindows()
    }

    func makeExpandedPanel(
        store: SessionStore,
        runtime: GhosttyRuntime,
        settingsStore: AppSettingsStore
    ) -> TerminalPanelWindow {
        // Floating rebinds this root on every show with the active slot's store
        // and title; the initial closures are mode-appropriate and each self
        // method guards on its mode, so they are safe no-ops in the other mode.
        let root = TerminalPanelChromeView(
            mode: mode,
            sessionStore: store,
            ghosttyRuntime: runtime,
            appSettingsStore: settingsStore,
            focusState: focusState,
            parentWorkspaceTitle: nil,
            onMinimize: { [weak self] in self?.minimize() },
            onClose: { [weak self] in self?.close() },
            onDismiss: { [weak self] in self?.dismiss(source: .programmatic) },
            onMakeWorkspace: { [weak self] in self?.makeWorkspace() }
        )
        let panel = TerminalPanelWindow(
            contentRect: NSRect(origin: .zero, size: preferredExpandedSize),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.contentViewController = FloatingPanelHostingController(
            rootView: AnyView(root.ignoresSafeArea())
        )
        configure(panel, cornerRadius: PopUpTerminalLayout.cornerRadius)
        configureExpandedChrome(panel)
        panel.contentMinSize = mode.minimumSize
        configureExpandedPanelActions(panel)
        panel.title = mode.windowTitle
        panel.setAccessibilityLabel(mode.windowTitle)
        observeExpandedPanelResize(panel)
        observeExpandedPanelMovement(panel)
        return panel
    }

    private func configureExpandedPanelActions(_ panel: TerminalPanelWindow) {
        panel.onPromote = { [weak self] in self?.makeWorkspace() }
        panel.onKeyStateChanged = { [weak self] isKey in
            guard let self else { return }
            let wasKey = self.focusState.isKeyWindow
            self.focusState.isKeyWindow = isKey
            // Companion keeps this flag-only; floating posts an external re-key
            // announcement on a later runloop turn (never mid-sendEvent).
            guard self.slots != nil else { return }
            guard
                Self.shouldAnnounceExternalReKey(
                    wasKey: wasKey,
                    isKey: isKey,
                    isVisible: self.isVisible,
                    isPresentingShow: self.isPresentingShow
                )
            else { return }
            let parentWorkspaceTitle = self.lastParentWorkspaceTitle
            DispatchQueue.main.async { [weak self] in
                self?.handleExternalReKeyReaction(parentWorkspaceTitle: parentWorkspaceTitle)
            }
        }
        panel.onResignKey = { [weak self] in
            self?.pendingFocusWork?.cancel()
            self?.pendingFocusWork = nil
            // Harmless no-op in companion (no pending confirmation there).
            self?.resetDismissConfirmation()
        }
        // ADR-0030: only floating mode arms Escape smart-dismiss. Companion
        // leaves this nil so TerminalPanelWindow delivers Escape to the TUI.
        panel.onEscapeDismiss =
            mode.interceptsBareEscape
            ? { [weak self] in self?.performEscapeDismiss() }
            : nil
    }

    private func observeExpandedPanelResize(_ panel: TerminalPanelWindow) {
        let center = NotificationCenter.default
        panelObservers.append(
            center.addObserver(
                forName: NSWindow.willStartLiveResizeNotification,
                object: panel,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.liveResizeCapture.start() }
            })
        panelObservers.append(
            center.addObserver(
                forName: NSWindow.didEndLiveResizeNotification,
                object: panel,
                queue: .main
            ) { [weak self, weak panel] _ in
                MainActor.assumeIsolated {
                    guard let self,
                        let panel,
                        let size = self.liveResizeCapture.finish(with: panel.frame.size)
                    else { return }
                    self.preferredExpandedSize = size
                    self.sizeStore.save(size, bucket: self.currentSizeBucket())
                    self.reanchorWindows()
                }
            })
    }

    private func observeExpandedPanelMovement(_ panel: TerminalPanelWindow) {
        let center = NotificationCenter.default
        // willMove fires for interactive drags only (not setFrame/setFrameOrigin,
        // not parent-driven child moves), so it cleanly marks "the user put the
        // panel somewhere" without a reanchor-suppression flag.
        panelObservers.append(
            center.addObserver(
                forName: NSWindow.willMoveNotification,
                object: panel,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.panelUserPositioned = true }
            })
        panelObservers.append(
            center.addObserver(
                forName: NSWindow.didChangeScreenNotification,
                object: panel,
                queue: .main
            ) { [weak self] _ in
                // Reclamp when the panel's OWN screen changes, not only the parent's —
                // a mid-run display unplug can strand the panel off-screen even if the
                // parent stays put. Also recall the new display's remembered size
                // unless a live resize is mid-flight (that would clobber the drag).
                // INT-799: a drag to another monitor sets panelUserPositioned before
                // this fires, so the reload can NOT gate on it — a dragged panel gets
                // the destination display's remembered SIZE at its dragged ORIGIN
                // (clamped to the new screen); an anchored panel re-anchors.
                MainActor.assumeIsolated {
                    guard let self, let panel = self.panel else { return }
                    // currentSizeBucket resolves panel.screen first, which AppKit has
                    // already updated to the destination display by the time this fires.
                    let decision = Self.displayChangeResize(
                        isResizing: self.liveResizeCapture.isResizing,
                        userPositioned: self.panelUserPositioned,
                        storedSize: self.sizeStore.load(bucket: self.currentSizeBucket()),
                        defaultSize: self.mode.defaultSize,
                        currentOrigin: panel.frame.origin,
                        newScreenVisibleFrame: panel.screen?.visibleFrame
                            ?? NSScreen.main?.visibleFrame ?? panel.frame
                    )
                    switch decision {
                    case .skip:
                        // INT-799: a live resize is in flight — the user is actively
                        // dragging this panel's edge. reanchorWindows() would call
                        // beginProgrammaticMutation(), clearing the live-resize
                        // capture's isActive so didEndLiveResize returns nil and the
                        // drag is never saved. Reanchoring mid-resize was never
                        // meaningful, so bail out entirely and leave the drag alone.
                        return
                    case .reanchor(let size):
                        self.preferredExpandedSize = size
                    case .applyFrame(let frame):
                        self.preferredExpandedSize = frame.size
                        self.liveResizeCapture.beginProgrammaticMutation()
                        panel.setFrame(frame, display: panel.isVisible)
                        self.liveResizeCapture.endProgrammaticMutation()
                    }
                    self.reanchorWindows()
                }
            })
    }

    private func makeCornerTab(
        store: SessionStore,
        settingsStore: AppSettingsStore
    ) -> NSPanel {
        let root = PopUpTerminalCornerTabView(
            sessionStore: store,
            appSettingsStore: settingsStore,
            onRestore: { [weak self] in self?.restore() }
        )
        let tab = NSPanel(
            contentRect: NSRect(origin: .zero, size: PopUpTerminalLayout.cornerTabSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        tab.contentViewController = FloatingPanelHostingController(
            rootView: AnyView(root.ignoresSafeArea())
        )
        configure(tab, cornerRadius: 12)
        tab.title = String(
            localized: "Minimized Terminal Companion",
            comment: "AppKit window title for the minimized Terminal Companion corner tab."
        )
        tab.setAccessibilityLabel(
            String(
                localized: "Minimized Terminal Companion",
                comment: "Accessibility label for the minimized Terminal Companion corner tab window."
            ))
        // willMove fires for interactive drags only (not setFrameOrigin, not
        // parent-driven child moves), so it cleanly marks "the user put the
        // tab somewhere" without a reanchor-suppression flag.
        panelObservers.append(
            NotificationCenter.default.addObserver(
                forName: NSWindow.willMoveNotification,
                object: tab,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.cornerTabUserPositioned = true }
            })
        panelObservers.append(
            NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeScreenNotification,
                object: tab,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.reanchorWindows() }
            })
        return tab
    }

    private func configure(_ panel: NSPanel, cornerRadius: CGFloat) {
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        if let contentView = panel.contentView {
            contentView.wantsLayer = true
            contentView.layer?.cornerRadius = cornerRadius
            contentView.layer?.masksToBounds = true
        }
    }

    private func configureExpandedChrome(_ panel: NSPanel) {
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.titlebarSeparatorStyle = .none
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        // Both modes are user-movable. Drags land on the header/footer chrome;
        // the terminal GhosttySurfaceNSView is first responder and consumes its
        // own drags for text selection, so window-background drags never fire
        // over the terminal — same behavior the old borderless floating panel had.
        panel.isMovable = true
        panel.isMovableByWindowBackground = true
    }
}
