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
    func transition(from source: NSWindow?, to destination: NSWindow?) {
        transitionRevision &+= 1
        let revision = transitionRevision
        PopUpTerminalWindowAttachment.attach(destination, to: parentWindow)
        reanchorWindows()
        guard let destination else { return }
        source?.alphaValue = 1
        // Reduce Motion crossfades in place; the default fold also animates the
        // source's frame onto the destination's.
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let destinationFrame = destination.frame
        // The fold is purely visual: put the source's frame back once it's
        // hidden, or the corner tab keeps the expanded panel's frame and
        // its 260x48 content floats centered in an invisible giant window
        // on the next minimize (reanchor only resets the origin).
        let sourceFrame = source?.frame
        liveResizeCapture.beginProgrammaticMutation()
        destination.alphaValue = 0
        destination.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduceMotion ? 0.12 : 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            if !reduceMotion {
                source?.animator().setFrame(destinationFrame, display: true)
            }
            source?.animator().alphaValue = 0
            destination.animator().alphaValue = 1
        } completionHandler: { [weak self] in
            Task { @MainActor in
                self?.liveResizeCapture.endProgrammaticMutation()
                guard self?.transitionRevision == revision else { return }
                source?.orderOut(nil)
                source?.alphaValue = 1
                if let source, let sourceFrame {
                    source.setFrame(sourceFrame, display: false)
                }
                destination.orderFrontRegardless()
                self?.reanchorWindows()
            }
        }
    }

    /// Sheets and modal alerts own input while presented; see `restore()`.
    var hasBlockingModalSession: Bool {
        NSApp.modalWindow != nil || NSApp.windows.contains { $0.attachedSheet != nil }
    }

    func reanchorWindows() {
        guard !isConfirmingClose else { return }
        guard
            let reference = parentWindow?.frame
                ?? NSScreen.main?.visibleFrame
                ?? NSScreen.screens.first?.visibleFrame,
            let screen = parentWindow?.screen?.visibleFrame
                ?? NSScreen.main?.visibleFrame
                ?? NSScreen.screens.first?.visibleFrame
        else { return }
        if let panel {
            reanchorPanel(panel, reference: reference, screen: screen)
        }
        reanchorCornerTab(reference: reference, screen: screen)
    }

    private func reanchorPanel(_ panel: NSPanel, reference: NSRect, screen: NSRect) {
        liveResizeCapture.beginProgrammaticMutation()
        defer { liveResizeCapture.endProgrammaticMutation() }
        if panelUserPositioned {
            // The user dragged the panel; honor their spot. Only clamp it
            // back onto the current screen so a display change can't strand
            // it. Do NOT reset the origin to the anchor. The child-window
            // link (companion) already carries it when the parent moves.
            // INT-799: clamp against the panel's OWN screen, not the
            // parent-derived one — a deliberate drag to another monitor must
            // not be snapped back to the parent's display.
            let clamped = Self.clampedToScreen(
                origin: panel.frame.origin,
                size: panel.frame.size,
                screen: panel.screen?.visibleFrame ?? screen
            )
            if clamped != panel.frame.origin {
                panel.setFrameOrigin(clamped)
            }
        } else {
            let effectiveBottomInset = mode.anchor == .center ? 0 : bottomInset
            let size = PopUpTerminalLayout.expandedSize(
                preferred: preferredExpandedSize,
                availableFrame: reference,
                minimumSize: mode.minimumSize,
                bottomInset: effectiveBottomInset
            )
            panel.setFrame(
                NSRect(
                    origin: Self.expandedOrigin(
                        mode: mode.anchor,
                        size: size,
                        reference: reference,
                        screen: screen,
                        bottomInset: effectiveBottomInset
                    ),
                    size: size
                ),
                display: panel.isVisible
            )
            // AppKit can veto the requested size (titlebar-inclusive minimum
            // beats contentMinSize) and grows the frame downward, burying the
            // footer. Re-derive the origin from the size that actually stuck.
            if panel.frame.size != size {
                panel.setFrameOrigin(
                    Self.expandedOrigin(
                        mode: mode.anchor,
                        size: panel.frame.size,
                        reference: reference,
                        screen: screen,
                        bottomInset: effectiveBottomInset
                    )
                )
            }
        }
    }

    private func reanchorCornerTab(reference: NSRect, screen: NSRect) {
        // Once the user drags the tab, keep their spot: the child-window link
        // already keeps it glued to the parent when the parent moves. Still
        // clamp it to the current screen, or a parent move to a smaller
        // display can strand the tab off-screen with no way to recover it.
        // Full setFrame, not setFrameOrigin: the tab's size is constant, and
        // re-asserting it heals any frame left behind by an interrupted fold.
        if let cornerTab {
            if cornerTabUserPositioned {
                let size = PopUpTerminalLayout.cornerTabSize
                let frame = cornerTab.frame
                // INT-799: clamp against the tab's OWN screen so a drag to
                // another monitor isn't snapped back to the parent's display.
                let clamped = Self.clampedToScreen(
                    origin: frame.origin,
                    size: size,
                    screen: cornerTab.screen?.visibleFrame ?? screen
                )
                if clamped != frame.origin || frame.size != size {
                    cornerTab.setFrame(
                        NSRect(origin: clamped, size: size),
                        display: cornerTab.isVisible
                    )
                }
            } else {
                cornerTab.setFrame(
                    NSRect(
                        origin: PopUpTerminalLayout.origin(
                            for: PopUpTerminalLayout.cornerTabSize,
                            referenceFrame: reference,
                            screenFrame: screen,
                            bottomInset: bottomInset
                        ),
                        size: PopUpTerminalLayout.cornerTabSize
                    ),
                    display: cornerTab.isVisible
                )
            }
        }
    }

    func observeParentWindow(_ window: NSWindow?) {
        guard let window else { return }
        let center = NotificationCenter.default
        for name in [
            NSWindow.didMoveNotification,
            NSWindow.didResizeNotification,
            NSWindow.didEndLiveResizeNotification,
            NSWindow.didChangeScreenNotification,
            NSWindow.didDeminiaturizeNotification,
        ] {
            parentObservers.append(
                center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.reanchorWindows() }
                })
        }
        parentObservers.append(
            center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.tearDown() }
            })
    }

    func removeParentObservers() {
        for observer in parentObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        parentObservers.removeAll()
    }

    func removePanelObservers() {
        for observer in panelObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        panelObservers.removeAll()
        liveResizeCapture.reset()
    }

    func attachWindowsToParent() {
        PopUpTerminalWindowAttachment.attach(panel, to: parentWindow)
        PopUpTerminalWindowAttachment.attach(cornerTab, to: parentWindow)
    }

    func detachWindowsFromParent() {
        if let panel { panel.parent?.removeChildWindow(panel) }
        if let cornerTab { cornerTab.parent?.removeChildWindow(cornerTab) }
    }
}
