import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import GhosttyKit
import UnicodeHygiene

extension GhosttySurfaceNSView {
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let scale = window?.backingScaleFactor {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.contentsScale = scale
            CATransaction.commit()
        }

        sizeDidChange(contentSize)
        if surface == nil {
            scheduleSurfaceCreationIfNeeded()
        }
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        // Window drag finished: re-derive from the settled geometry and apply.
        // We force the immediate path rather than trusting `inLiveResize` to
        // already read false inside this callback — that keeps the settled size
        // authoritative even if AppKit/SwiftUI reports the view as still live
        // here. Re-deriving from `contentSize` (rather than replaying a captured
        // state) makes the final size correct regardless of how the last
        // in-drag layout pass landed.
        updateSurfaceSize(contentSize, creatingIfNeeded: false, forceImmediateApply: true)
    }

    func updateMouseOverLink(_ link: String?) {
        guard inputState.mouseOverLink != link else {
            return
        }

        inputState.mouseOverLink = link
        discardCursorRects()
        window?.invalidateCursorRects(for: self)
        updateLinkPeek(for: link)
    }

    /// Handles `GHOSTTY_ACTION_MOUSE_SHAPE` through the same
    /// `resetCursorRects()`/`addCursorRect` mechanism as `updateMouseOverLink`.
    func setCursorShape(_ shape: ghostty_action_mouse_shape_e) {
        guard let style = GhosttyCursorMapper.style(for: shape) else {
            // Unknown/unmapped shape: leave the current cursor unchanged,
            // matching Ghostty's own `default: return` (SurfaceView_AppKit.swift:528-530).
            return
        }

        inputState.terminalCursorShape = style.nsCursor
        discardCursorRects()
        window?.invalidateCursorRects(for: self)
    }

    /// Handles `GHOSTTY_ACTION_MOUSE_VISIBILITY`. Direct port of Ghostty's
    /// `setCursorVisibility` (`SurfaceView_AppKit.swift:533-539`) — mouse-hide-
    /// while-typing is the only caller today, so `NSCursor.setHiddenUntilMouseMoves`
    /// is the right primitive rather than manual show/hide bookkeeping.
    func setCursorVisibility(_ visible: Bool) {
        inputState.terminalCursorVisible = visible
        NSCursor.setHiddenUntilMouseMoves(!visible)
    }

    func applyTerminalColorScheme(_ colorScheme: ghostty_color_scheme_e) {
        // libghostty's surface mutation APIs must be invoked on the main
        // thread. `NSView` inherits `@MainActor` from AppKit, so this method
        // is MainActor-isolated by default — do not relax to `nonisolated`
        // without routing through `MainActor.run`.
        guard let surface else {
            return
        }

        if Self.terminalDiagnosticsEnabled {
            Self.terminalDiagnosticsLogger.info(
                """
                terminal-diagnostics event=surface-color-scheme-apply \
                pane=\(self.paneID.uuidString.prefix(8), privacy: .public) \
                scheme=\(Self.terminalColorSchemeName(colorScheme), privacy: .public)
                """
            )
        }
        ghostty_surface_set_color_scheme(surface, colorScheme)
    }

    func refreshBrowserInset() {
        if pane.isBrowser, let surface, let scrollContainer {
            let nativeSize = ghostty_surface_size(surface)
            // The first viewport cell exposes Ghostty’s actual left padding in points.
            var point = ghostty_point_s()
            point.tag = GHOSTTY_POINT_VIEWPORT
            point.coord = GHOSTTY_POINT_COORD_EXACT
            var selection = ghostty_selection_s()
            selection.top_left = point
            selection.bottom_right = point
            var cell = ghostty_text_s()
            let scale = backingSize(for: CGSize(width: 1, height: 1)).width
            var gridWidth = frame.width
            var leftPadding: CGFloat = 0
            if ghostty_surface_read_text(surface, selection, &cell) {
                defer { ghostty_surface_free_text(surface, &cell) }
                if cell.tl_px_x >= 0, nativeSize.columns > 0, nativeSize.cell_width_px > 0 {
                    gridWidth = CGFloat(nativeSize.columns) * CGFloat(nativeSize.cell_width_px) / scale
                    leftPadding = cell.tl_px_x
                }
            }
            scrollContainer.updateBrowserInset(gridWidth: gridWidth, leftPadding: leftPadding, scale: scale)
        }
    }

    func updateCellSize(backingWidth: Double, backingHeight: Double) {
        let backingSize = NSSize(width: backingWidth, height: backingHeight)
        cellSize = convertFromBacking(backingSize)
        refreshBrowserInset()
        scrollContainer?.surfaceMetricsDidChange()

        if Self.terminalDiagnosticsEnabled {
            Self.terminalDiagnosticsLogger.info(
                """
                terminal-diagnostics event=surface-cell-size \
                pane=\(self.paneID.uuidString.prefix(8), privacy: .public) \
                backing_px=\(GhosttySurfaceDiagnosticsFormat.sizeDescription(backingSize), privacy: .public) \
                points=\(GhosttySurfaceDiagnosticsFormat.sizeDescription(self.cellSize), privacy: .public)
                """
            )
        }
    }

    func updateScrollbar(total: UInt64, offset: UInt64, length: UInt64) {
        let next = SurfaceScrollbar(total: total, offset: offset, length: length)
        if next != scrollbar { terminalAccessibilityScreenContentsCache.invalidate() }
        if next.rowsBelowVisibleStart > 0 {
            cancelAccessibilityOutputAnnouncement()
            terminalEventState.lastAccessibilityScrollbar = nil
        }
        scrollbar = next
        scrollContainer?.surfaceMetricsDidChange()

        if Self.terminalDiagnosticsEnabled {
            Self.terminalDiagnosticsLogger.info(
                """
                terminal-diagnostics event=surface-scrollbar \
                pane=\(self.paneID.uuidString.prefix(8), privacy: .public) \
                total=\(total, privacy: .public) \
                offset=\(offset, privacy: .public) \
                length=\(length, privacy: .public)
                """
            )
        }
    }

    static func terminalColorSchemeName(_ colorScheme: ghostty_color_scheme_e) -> String {
        // Imported C enums can't use `@unknown default` (the type isn't
        // `@frozen` in the Swift sense), so a regular `default` branch is
        // the right guard against libghostty growing a third value.
        switch colorScheme {
        case GHOSTTY_COLOR_SCHEME_LIGHT: return "light"
        case GHOSTTY_COLOR_SCHEME_DARK: return "dark"
        default: return "unknown"
        }
    }

    /// Per-host single-flight cache of the resolved remote `$HOME`, keyed by ssh
    /// destination (`user@host`). Stores the in-flight *resolution task*, not just
    /// the final string, so two panes attaching to the same host at once share
    /// one ssh round trip instead of racing two. A user's home on a given host is
    /// process-stable, so a succeeded task is kept for the process lifetime.
    /// Keying by `sshDestination` deliberately does not detect a mid-session
    /// ssh-config alias re-point.
    @MainActor private static var remoteHomeTasks: [String: Task<String?, Never>] = [:]

    /// Returns the remote `$HOME`, awaiting the in-flight per-host resolution when
    /// one exists and otherwise starting exactly one. Cache read/write stays on
    /// the main actor; only the first miss pays the ssh round trip. A failed
    /// resolution is not cached — the creating call clears its own slot so the
    /// next attach retries.
    @MainActor static func cachedRemoteHome(controlPath: String, remote: RemoteTarget) async -> String? {
        let key = remote.sshDestination
        if let inFlight = remoteHomeTasks[key] {
            return await inFlight.value
        }
        let task = Task { await resolveRemoteHome(controlPath: controlPath, remote: remote) }
        remoteHomeTasks[key] = task
        let home = await task.value
        if home == nil {
            // Only the creating call reaches here for a failed slot: the failed
            // task stays in the dict until now, so any concurrent caller awaited
            // it (hit the in-flight branch) rather than starting a new one. Under
            // MainActor serialization that makes this removal race-free — it can
            // never clobber a newer successful task, because none could have been
            // created while this one still occupied the slot.
            remoteHomeTasks[key] = nil
        }
        return home
    }

    /// Read-only remote `$HOME` probe over the shared ControlMaster.
    /// `nonisolated` keeps ssh work off the main actor. Returns nil on failure
    /// or an unusable path, so the attach can continue without the bridge.
    nonisolated static func resolveRemoteHome(controlPath: String, remote: RemoteTarget) async -> String? {
        let command = AmxBackend.bridgeHomeResolutionCommand(controlPath: controlPath, remote: remote)
        guard let data = try? await BridgeExecChannel.run(command: command, stdin: nil) else {
            return nil
        }
        let home = UnicodeHygiene.repairedUTF8(data).trimmingCharacters(in: .whitespacesAndNewlines)
        guard home.hasPrefix("/"), !home.contains("\0") else { return nil }
        return home
    }

    /// Read-only managed-target gate. A compatible installed helper is the
    /// capability marker for this gate; absent or garbage
    /// output fails open to a normal remote terminal with rich chrome disabled.
    nonisolated static func remoteHelperSupportsBridge(
        controlPath: String,
        remote: RemoteTarget,
        helperPath: String
    ) async -> Bool {
        let command = AmxBackend.bridgeHelperVersionCommand(
            controlPath: controlPath,
            remote: remote,
            helperPath: helperPath
        )
        guard let data = try? await BridgeExecChannel.run(command: command, stdin: nil) else {
            return false
        }
        let features = RemoteHelperInstaller.featureCapabilities(
            helperVersionOutput: UnicodeHygiene.repairedUTF8(data)
        )
        return features.bridge && features.handoff && features.liveness
    }
}
