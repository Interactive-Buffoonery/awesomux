import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import Carbon.HIToolbox
import Darwin
import DesignSystem
import Foundation
import GhosttyKit
import Observation
import SwiftUI
import UnicodeHygiene
import os

extension GhosttyRuntime {
    nonisolated static func wakeup(_ userdata: UnsafeMutableRawPointer?) {
        guard let userdata else {
            return
        }

        let runtime = Unmanaged<GhosttyRuntime>
            .fromOpaque(userdata)
            .takeUnretainedValue()

        runtime.wakeupCoalescer.schedule {
            Task { @MainActor in
                runtime.wakeupCoalescer.clearPending()
                runtime.tick()
            }
        }
    }

    nonisolated static func action(
        _ app: ghostty_app_t?,
        target: ghostty_target_s,
        action: ghostty_action_s
    ) -> Bool {
        switch action.tag {
        case GHOSTTY_ACTION_SECURE_INPUT, GHOSTTY_ACTION_SET_TITLE, GHOSTTY_ACTION_SET_TAB_TITLE, GHOSTTY_ACTION_PWD:
            return sessionAction(target, action)
        case GHOSTTY_ACTION_RING_BELL, GHOSTTY_ACTION_DESKTOP_NOTIFICATION:
            return attentionAction(target, action)
        case GHOSTTY_ACTION_COMMAND_FINISHED:
            return commandFinishedAction(target, action)
        case GHOSTTY_ACTION_MOUSE_OVER_LINK, GHOSTTY_ACTION_MOUSE_SHAPE, GHOSTTY_ACTION_MOUSE_VISIBILITY:
            return pointerAction(target, action)
        case GHOSTTY_ACTION_PROGRESS_REPORT, GHOSTTY_ACTION_SHOW_CHILD_EXITED:
            return processAction(target, action)
        case GHOSTTY_ACTION_CELL_SIZE, GHOSTTY_ACTION_SCROLLBAR, GHOSTTY_ACTION_SELECTION_CHANGED:
            return geometryAction(target, action)
        case GHOSTTY_ACTION_START_SEARCH, GHOSTTY_ACTION_END_SEARCH, GHOSTTY_ACTION_SEARCH_TOTAL, GHOSTTY_ACTION_SEARCH_SELECTED:
            return searchAction(target, action)
        case GHOSTTY_ACTION_OPEN_URL:
            return openURLAction(target, action)
        case GHOSTTY_ACTION_RENDERER_HEALTH,
            GHOSTTY_ACTION_SIZE_LIMIT,
            GHOSTTY_ACTION_QUIT_TIMER:
            return true

        default:
            return Self.shouldClaimIgnoredGhosttyApplicationAction(action.tag)
        }
    }

    nonisolated private static func sessionAction(_ target: ghostty_target_s, _ action: ghostty_action_s) -> Bool {
        guard let view = surfaceView(from: target) else { return false }
        switch action.tag {
        case GHOSTTY_ACTION_SECURE_INPUT:
            guard let mode = secureInputMode(action.action.secure_input) else {
                return false
            }

            assert(
                Thread.isMainThread,
                "GHOSTTY_ACTION_SECURE_INPUT fired off-main — the " + "secure_input callback assumption no longer holds"
            )
            onMainThreadSynchronously {
                view.runtime.applySecureInput(mode, for: view.paneID)
            }
            return true

        case GHOSTTY_ACTION_SET_TITLE, GHOSTTY_ACTION_SET_TAB_TITLE:
            let title = String(cString: action.action.set_title.title)
            // A `Task` here leaves a gap for `update(session:pane:)` to repoint
            // this view at a different pane before the write lands — same race
            // INT-587 fixed for GHOSTTY_ACTION_PROGRESS_REPORT below (INT-608).
            // OSC 0/2 (title) is parsed from PTY output like OSC 9;4 (progress),
            // so it shares that case's ghostty_app_tick-only assumption too.
            assert(
                Thread.isMainThread,
                "GHOSTTY_ACTION_SET_TITLE fired off-main — the ghostty_app_tick-only assumption no longer holds"
            )
            onMainThreadSynchronously {
                view.updateTerminalTitle(title)
            }
            return true

        case GHOSTTY_ACTION_PWD:
            let workingDirectory = String(cString: action.action.pwd.pwd)
            // Same pane-recycle race as GHOSTTY_ACTION_SET_TITLE above (INT-608).
            // OSC 7 (pwd) is parsed from PTY output like OSC 9;4 (progress), so
            // it shares that case's ghostty_app_tick-only assumption too.
            assert(
                Thread.isMainThread,
                "GHOSTTY_ACTION_PWD fired off-main — the ghostty_app_tick-only assumption no longer holds"
            )
            onMainThreadSynchronously {
                if !view.consumeRemotePwdEnvelope(workingDirectory, source: target.target.surface) {
                    view.updateWorkingDirectory(workingDirectory)
                }
            }
            return true

        default:
            return false
        }
    }

    nonisolated private static func attentionAction(_ target: ghostty_target_s, _ action: ghostty_action_s) -> Bool {
        guard let view = surfaceView(from: target), let callbackSurface = target.target.surface else { return false }
        switch action.tag {
        case GHOSTTY_ACTION_RING_BELL:
            onMainThreadSynchronously {
                guard view.surface == callbackSurface, view.currentMouseSurfaceIdentity != nil else { return }
                let observedAt = ProcessInfo.processInfo.systemUptime
                let wasBackground = GhosttySurfaceNSView.shouldMarkGenericOutputNeedsAttention(
                    isKeyWindow: view.window?.isKeyWindow == true,
                    isSelectedWorkspace: view.sessionStore.selectedSessionID == view.sessionID)
                let enabled = view.runtime.shouldOutputMarkAttention
                view.enqueueTerminalAttentionEvent { view in
                    guard enabled, view.runtime.shouldOutputMarkAttention else { return }
                    view.markNeedsAttention(reason: .bell, observedAt: observedAt, wasBackground: wasBackground)
                }
            }
            return true

        case GHOSTTY_ACTION_DESKTOP_NOTIFICATION:
            let notification = action.action.desktop_notification
            let title = String(cString: notification.title)
            let body = String(cString: notification.body)
            onMainThreadSynchronously {
                guard view.surface == callbackSurface, view.currentMouseSurfaceIdentity != nil else { return }
                let observedAt = ProcessInfo.processInfo.systemUptime
                let wasBackground = GhosttySurfaceNSView.shouldMarkGenericOutputNeedsAttention(
                    isKeyWindow: view.window?.isKeyWindow == true,
                    isSelectedWorkspace: view.sessionStore.selectedSessionID == view.sessionID)
                let enabled = view.runtime.shouldOutputMarkAttention
                view.enqueueTerminalAttentionEvent { view in
                    switch Self.desktopNotificationEffect(
                        title: title, body: body, outputMarksAttention: enabled && view.runtime.shouldOutputMarkAttention)
                    {
                    case .ignore: break
                    case .markNeedsAttention:
                        view.markNeedsAttention(reason: .desktopNotification, observedAt: observedAt, wasBackground: wasBackground)
                    }
                }
            }
            return true

        default:
            return false
        }
    }

    nonisolated private static func commandFinishedAction(_ target: ghostty_target_s, _ action: ghostty_action_s) -> Bool {
        guard let view = surfaceView(from: target), let callbackSurface = target.target.surface else { return false }
        let exitCode = action.action.command_finished.exit_code
        let durationNanoseconds = action.action.command_finished.duration
        let finishedAt = Date().timeIntervalSinceReferenceDate
        onMainThreadSynchronously {
            guard view.surface == callbackSurface, view.currentMouseSurfaceIdentity != nil else { return }
            // Drain with bell/desktop callbacks in arrival order, outside the native callback lock.
            // Completion probes other surfaces, so running it synchronously here is unsafe.
            view.enqueueTerminalAttentionEvent { view in
                view.handleCommandFinished(
                    exitCode: exitCode, durationNanoseconds: durationNanoseconds, finishedAt: finishedAt)
            }
        }
        return true
    }

    nonisolated private static func pointerAction(_ target: ghostty_target_s, _ action: ghostty_action_s) -> Bool {
        guard let view = surfaceView(from: target) else { return false }
        switch action.tag {
        case GHOSTTY_ACTION_MOUSE_OVER_LINK:
            let link = string(
                pointer: action.action.mouse_over_link.url,
                length: action.action.mouse_over_link.len
            )
            view.nativeMouseLink.withLock { $0.updateTarget(link) }
            Task { @MainActor in
                view.updateMouseOverLink(link)
                if let link, !link.isEmpty {
                    view.sessionStore.recordRecentTerminalLink(
                        sessionID: view.sessionID,
                        paneID: view.paneID,
                        value: link
                    )
                }
            }
            return true

        case GHOSTTY_ACTION_MOUSE_SHAPE:
            let shape = action.action.mouse_shape
            view.nativeMouseLink.withLock { $0.updatePointer(shape == GHOSTTY_MOUSE_SHAPE_POINTER) }
            Task { @MainActor in
                view.setCursorShape(shape)
            }
            return true

        case GHOSTTY_ACTION_MOUSE_VISIBILITY:
            let visibility = action.action.mouse_visibility
            Task { @MainActor in
                switch visibility {
                case GHOSTTY_MOUSE_VISIBLE:
                    view.setCursorVisibility(true)
                case GHOSTTY_MOUSE_HIDDEN:
                    view.setCursorVisibility(false)
                default:
                    break
                }
            }
            return true

        default:
            return false
        }
    }

    nonisolated private static func processAction(_ target: ghostty_target_s, _ action: ghostty_action_s) -> Bool {
        guard let view = surfaceView(from: target) else { return false }
        switch action.tag {
        case GHOSTTY_ACTION_PROGRESS_REPORT:
            let progressReport = SurfaceProgressReport(
                action.action.progress_report
            ).terminalProgressReport
            // Dispatch SYNCHRONOUSLY via `onMainThreadSynchronously`, not `Task { @MainActor }`.
            // `Task` queues and returns immediately, leaving a gap where
            // `update(session:pane:...)` can re-point this same, still-alive
            // view at a DIFFERENT pane before the queued work runs — `[weak
            // view]` only guards deallocation, not that in-place repoint, so
            // the write would land on the wrong pane's store entry. A
            // synchronous call has no such gap: this dispatch either runs to
            // completion before `action()` returns, or (off-main) blocks the
            // caller until it does — either way nothing else can run on the
            // main actor in between to reassign `view.paneID`.
            //
            // OSC 9;4 progress reports reach action_cb through the surface-message
            // mailbox drained by ghostty_app_tick, which this app calls on the
            // main actor. Other action callbacks can arrive outside tick().
            // Assert this contract before the synchronous MainActor hop: an
            // off-main caller could hold a lock needed by the main queue.
            assert(
                Thread.isMainThread,
                "GHOSTTY_ACTION_PROGRESS_REPORT fired off-main — the " + "ghostty_app_tick-only assumption above no longer holds"
            )
            onMainThreadSynchronously {
                view.updateProgressReport(progressReport)
            }
            return true

        case GHOSTTY_ACTION_SHOW_CHILD_EXITED:
            // Synchronous for the same reason as the progress report above, and
            // safe for the same reason: child-exited reaches `action_cb` only
            // through the surface-message mailbox that `ghostty_app_tick`
            // drains, and this codebase ticks only from the main actor.
            //
            // The return value is load-bearing in a way most cases' is not:
            // claiming the action tells libghostty to skip its own "Process
            // exited. Press any key…" screen, so it must be claimed ONLY by a
            // pane that really did take the exit over.
            //
            // Only the DECISION is synchronous. `handleChildExited` defers the
            // teardown itself to a later main-actor turn, because
            // `Surface.childExited` goes on using the surface after this returns
            // and the teardown frees it — see that method for the full trace.
            // That is also why this case does not repeat the neighbouring
            // `closeSurface` callback's dispatch shape: it splits the two halves
            // rather than deferring both.
            assert(
                Thread.isMainThread,
                "GHOSTTY_ACTION_SHOW_CHILD_EXITED fired off-main — the "
                    + "ghostty_app_tick-only assumption no longer holds"
            )
            return onMainThreadSynchronously {
                view.handleChildExited()
            }

        default:
            return false
        }
    }

    nonisolated private static func geometryAction(_ target: ghostty_target_s, _ action: ghostty_action_s) -> Bool {
        guard let view = surfaceView(from: target) else { return false }
        switch action.tag {
        case GHOSTTY_ACTION_CELL_SIZE:
            let cellSize = action.action.cell_size
            Task { @MainActor in
                view.updateCellSize(
                    backingWidth: Double(cellSize.width),
                    backingHeight: Double(cellSize.height)
                )
            }
            return true

        case GHOSTTY_ACTION_SCROLLBAR:
            guard let callbackSurface = target.target.surface else {
                return false
            }

            let scrollbar = action.action.scrollbar
            Task { @MainActor in
                guard view.surface == callbackSurface else { return }
                view.updateScrollbar(
                    total: scrollbar.total,
                    offset: scrollbar.offset,
                    length: scrollbar.len
                )
            }
            return true

        case GHOSTTY_ACTION_SELECTION_CHANGED:
            Task { @MainActor in
                view.scheduleAccessibilitySelectionChangeAnnouncement()
            }
            return true

        default:
            return false
        }
    }

    nonisolated private static func searchAction(_ target: ghostty_target_s, _ action: ghostty_action_s) -> Bool {
        guard let view = surfaceView(from: target) else { return false }
        switch action.tag {
        case GHOSTTY_ACTION_START_SEARCH:
            let needle = String(cString: action.action.start_search.needle)
            assert(
                Thread.isMainThread,
                "GHOSTTY_ACTION_START_SEARCH fired off-main — the " + "start_search binding-action callback assumption no longer holds"
            )
            onMainThreadSynchronously {
                view.updateSearchStarted(needle: needle)
            }
            return true

        case GHOSTTY_ACTION_END_SEARCH:
            assert(
                Thread.isMainThread,
                "GHOSTTY_ACTION_END_SEARCH fired off-main — the " + "end_search binding-action callback assumption no longer holds"
            )
            onMainThreadSynchronously {
                view.updateSearchEnded()
            }
            return true

        case GHOSTTY_ACTION_SEARCH_TOTAL:
            let total = Int(action.action.search_total.total)
            assert(
                Thread.isMainThread,
                "GHOSTTY_ACTION_SEARCH_TOTAL fired off-main — the " + "ghostty_app_tick-only assumption no longer holds"
            )
            onMainThreadSynchronously {
                view.updateSearchTotal(total)
            }
            return true

        case GHOSTTY_ACTION_SEARCH_SELECTED:
            let selected = Int(action.action.search_selected.selected)
            assert(
                Thread.isMainThread,
                "GHOSTTY_ACTION_SEARCH_SELECTED fired off-main — the " + "ghostty_app_tick-only assumption no longer holds"
            )
            onMainThreadSynchronously {
                view.updateSearchSelected(selected)
            }
            return true

        default:
            return false
        }
    }

}
