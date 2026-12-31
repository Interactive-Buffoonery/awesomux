import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPIAccess
import DesignSystem
import os
import SwiftUI
import UniformTypeIdentifiers
@preconcurrency import UserNotifications

extension AppDelegate {
    /// Workspace-selection shortcuts (⌘1…⌘9, ⇧⌘[ / ⇧⌘]) leak through the
    /// floating terminal panel; unconditional surfacing would let them steal
    /// key status from the panel mid-use. Only surface when no primary window
    /// is on screen — the zero-window/miniaturized case.
    func surfacePrimaryWindowIfNotVisible(
        caller: StaticString = #function,
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) {
        if let window = NSApp.windows.first(where: { $0.isAwesoMuxPrimaryContentWindow }),
            window.isVisible, !window.isMiniaturized
        {
            WindowOrderDiagnostics.logSurfacePrimaryWindow(
                event: "surface-primary-window-skipped-visible",
                caller: caller,
                fileID: fileID,
                line: line
            )
            return
        }
        surfacePrimaryWindow(caller: caller, fileID: fileID, line: line)
    }

    /// Bring the app forward and surface the singleton primary content window
    /// after an app-level workspace action, opening it first when the app is
    /// alive with no visible primary window.
    func surfacePrimaryWindow(
        caller: StaticString = #function,
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) {
        WindowOrderDiagnostics.logSurfacePrimaryWindow(
            event: "surface-primary-window-begin",
            caller: caller,
            fileID: fileID,
            line: line
        )
        NSApp.activate(ignoringOtherApps: true)
        let primaryWindow = NSApp.windows
            .first(where: { $0.isAwesoMuxPrimaryContentWindow })
            .map { window in
                PrimaryWindowSurfaceWindow(
                    isMiniaturized: window.isMiniaturized,
                    deminiaturize: { window.deminiaturize(nil) },
                    orderFront: { window.makeKeyAndOrderFront(nil) }
                )
            }
        PrimaryWindowSurfacer.surface(
            window: primaryWindow,
            openPrimaryWindow: openPrimaryWindow,
            beep: { NSSound.beep() }
        )
        WindowOrderDiagnostics.logSurfacePrimaryWindow(
            event: "surface-primary-window-end",
            caller: caller,
            fileID: fileID,
            line: line
        )
    }

    /// Both `shouldSaveApplicationState` and `shouldRestoreApplicationState`
    /// read the same hidden default. awesoMux restores workspaces/sessions
    /// through `SessionPersistence`; AppKit persistent window restoration can
    /// resurrect stale SwiftUI window identifiers after a crash and leave the
    /// app running with no visible window. Keep the hidden default off until
    /// the persistence story deliberately grows AppKit window restoration.
    private var appKitStateRestorationEnabled: Bool {
        UserDefaults.standard.bool(forKey: SettingsKey.appKitStateRestorationEnabled)
    }

    func application(
        _ application: NSApplication,
        shouldSaveApplicationState coder: NSCoder
    ) -> Bool {
        appKitStateRestorationEnabled
    }

    func application(
        _ application: NSApplication,
        shouldRestoreApplicationState coder: NSCoder
    ) -> Bool {
        appKitStateRestorationEnabled
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        windowOrderDiagnostics.start()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        ShortcutDiagnostics.log(
            "stage=applicationDidFinishLaunching applicationClass=\(NSStringFromClass(type(of: NSApp!))) customApplication=\(NSApp is AwesoMuxApplication)"
        )
        #if DEBUG
            MenuTreeDiagnostics.startIfRequested()
            if !(NSApp is AwesoMuxApplication) {
                assertionFailure("Expected NSApp to be AwesoMuxApplication for app-level shortcuts.")
            }
        #endif

        // Without a delegate, macOS silently files foreground notifications
        // instead of consulting our presentation policy.
        UNUserNotificationCenter.current().delegate = self

        // Sweep stale temp PNGs once per launch in the background to avoid a
        // main-thread directory walk on every image paste.
        ClipboardPasteImageStore.scheduleCleanup()

        installWindowFrameObservers()
    }

    private func installWindowFrameObservers() {
        let center = NotificationCenter.default
        // SwiftUI can assign the primary role before or after the first key event.
        for name in [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didDeminiaturizeNotification,
            Notification.Name.awesoMuxWindowRoleDidChange,
        ] {
            center.addObserver(self, selector: #selector(primaryWindowDidAppear(_:)), name: name, object: nil)
        }
        center.addObserver(
            self,
            selector: #selector(screenParametersDidChange(_:)),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        for window in NSApp.windows where window.isVisible {
            validatePrimaryWindowFrame(window)
        }
    }

    @objc
    private func primaryWindowDidAppear(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
            window.isAwesoMuxPrimaryContentWindow, !validatedPrimaryWindows.contains(window)
        else { return }
        // The role can arrive during SwiftUI layout, before the window is ordered in.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let window, window.isVisible else { return }
            self?.validatePrimaryWindowFrame(window)
        }
    }

    @objc
    private func screenParametersDidChange(_ notification: Notification) {
        // Let AppKit finish moving windows and updating the screen list first.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.validatedPrimaryWindows.removeAllObjects()
            for window in NSApp.windows where window.isVisible {
                self.validatePrimaryWindowFrame(window)
            }
        }
    }

    /// Validate once per opening and display configuration. Ordinary key changes,
    /// moves and resizes must leave the user's placement alone.
    private func validatePrimaryWindowFrame(_ window: NSWindow) {
        guard window.isAwesoMuxPrimaryContentWindow, !validatedPrimaryWindows.contains(window) else { return }
        installPrimaryWindowFrameSaver()

        guard !window.isMiniaturized else { return }
        if window.styleMask.contains(.fullScreen) || window.isZoomed || window.inLiveResize {
            validatedPrimaryWindows.add(window)
            return
        }

        // A non-finite frame or missing screen may be transient. Leave the
        // window eligible for another check when it next becomes key.
        guard let clamped = PrimaryWindowFramePersistence.clampedFrame(for: window.frame) else { return }
        validatedPrimaryWindows.add(window)
        guard clamped != window.frame else { return }
        logger.info("clampedPrimaryWindowFrame reason=offscreenOrOversized")
        window.setFrame(clamped, display: true)
    }

    /// Persist the primary window's frame under our stable key on every
    /// resize/move so the next launch restores it. One-shot install;
    /// the observers live for the process. `didResize` (not just
    /// `didEndLiveResize`) is intentional — it also captures programmatic resizes
    /// from a tiling WM or a display reconfiguration, which is exactly the state
    /// we want remembered.
    private func installPrimaryWindowFrameSaver() {
        guard !didInstallPrimaryWindowFrameSaver else { return }
        didInstallPrimaryWindowFrameSaver = true
        let center = NotificationCenter.default
        // object: nil (NOT the specific window) — SwiftUI can recreate the
        // content NSWindow for a `Window` scene after launch, which would orphan
        // a window-scoped observer; we filter to the primary content window
        // inside the handler.
        for name in [
            NSWindow.didResizeNotification,
            NSWindow.didMoveNotification,
            NSWindow.didEndLiveResizeNotification,
        ] {
            center.addObserver(
                self,
                selector: #selector(savePrimaryWindowFrame(_:)),
                name: name,
                object: nil
            )
        }
        // Closing the primary window does NOT quit the installed app (see
        // applicationShouldTerminateAfterLastWindowClosed; reopen via Dock). A
        // resize within the debounce window followed by a close would otherwise
        // leave the pending save to fire with no window left and drop the last
        // frame. Flush synchronously from the closing window before it releases.
        center.addObserver(
            self,
            selector: #selector(primaryWindowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: nil
        )
    }

    @objc
    private func primaryWindowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        validatedPrimaryWindows.remove(window)
        if primaryWindowForFrameSave === window { primaryWindowForFrameSave = nil }
        guard window.isAwesoMuxPrimaryContentWindow else { return }
        pendingPrimaryWindowFrameSave?.cancel()
        pendingPrimaryWindowFrameSave = nil
        guard !window.styleMask.contains(.fullScreen),
            !window.isZoomed,
            !window.isMiniaturized
        else {
            return
        }
        // Save the closing window's frame directly — `persistPrimaryWindowFrame`
        // falls back to `NSApp.keyWindow`/`mainWindow`, which are already nil by
        // the time the debounced work would have fired.
        PrimaryWindowFramePersistence.save(window.frame)
    }

    @objc
    private func savePrimaryWindowFrame(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        guard window.isAwesoMuxPrimaryContentWindow else { return }
        // `didResize`/`didMove` fire continuously through a live drag (and a
        // tiling WM's nudges), so coalesce: persist only the settled frame once
        // the stream goes quiet. Avoids a per-frame UserDefaults write storm and
        // never persists a transitional mid-drag frame.
        primaryWindowForFrameSave = window
        pendingPrimaryWindowFrameSave?.cancel()
        let work = DispatchWorkItem {
            MainActor.assumeIsolated { [weak self] in
                guard let self else { return }
                self.pendingPrimaryWindowFrameSave = nil
                self.persistPrimaryWindowFrame()
            }
        }
        pendingPrimaryWindowFrameSave = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.frameSaveDebounceInterval, execute: work
        )
    }

    /// Persist the current primary window's frame immediately (the debounced
    /// saver and the terminate flush both call this). Re-checks transient state
    /// at call time so a frame settled into fullscreen/zoom/mini isn't persisted.
    func persistPrimaryWindowFrame() {
        guard let window = windowForPrimaryFramePersistence(),
            !window.styleMask.contains(.fullScreen),
            !window.isZoomed,
            !window.isMiniaturized
        else {
            return
        }
        PrimaryWindowFramePersistence.save(window.frame)
    }

    private func windowForPrimaryFramePersistence() -> NSWindow? {
        [
            primaryWindowForFrameSave,
            NSApp.keyWindow,
            NSApp.mainWindow,
        ]
        .compactMap(\.self)
        .first { $0.isAwesoMuxPrimaryContentWindow }
    }
}
