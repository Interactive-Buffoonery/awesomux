import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import Observation
import SwiftUI

struct CommandPaletteClickToggleState {
    private var pendingMouseUp: NSEvent.EventType?

    mutating func recordResignDismiss(during eventType: NSEvent.EventType?) -> Bool {
        switch eventType {
        case .leftMouseDown:
            pendingMouseUp = .leftMouseUp
        case .rightMouseDown:
            pendingMouseUp = .rightMouseUp
        case .otherMouseDown:
            pendingMouseUp = .otherMouseUp
        default:
            return false
        }
        return true
    }

    func isPendingMouseUp(_ eventType: NSEvent.EventType) -> Bool {
        eventType == pendingMouseUp
    }

    mutating func consumeToggle(during eventType: NSEvent.EventType?) -> Bool {
        guard eventType == pendingMouseUp else { return false }
        pendingMouseUp = nil
        return true
    }

    mutating func cancel() {
        pendingMouseUp = nil
    }
}

@MainActor
final class CommandPaletteClickToggleTracker {
    typealias AddEventMonitor = (
        NSEvent.EventTypeMask,
        @escaping (NSEvent) -> NSEvent?
    ) -> Any?
    typealias RemoveEventMonitor = (Any) -> Void

    private var state = CommandPaletteClickToggleState()
    private var eventMonitor: Any?
    private var applicationResignObserver: NSObjectProtocol?
    private let notificationCenter: NotificationCenter
    private let addEventMonitor: AddEventMonitor
    private let removeEventMonitor: RemoveEventMonitor

    init(
        notificationCenter: NotificationCenter = .default,
        addEventMonitor: @escaping AddEventMonitor = { mask, handler in
            NSEvent.addLocalMonitorForEvents(matching: mask, handler: handler)
        },
        removeEventMonitor: @escaping RemoveEventMonitor = NSEvent.removeMonitor
    ) {
        self.notificationCenter = notificationCenter
        self.addEventMonitor = addEventMonitor
        self.removeEventMonitor = removeEventMonitor
    }

    func recordResignDismiss(during eventType: NSEvent.EventType?) {
        guard state.recordResignDismiss(during: eventType) else { return }
        removeObservation()
        installObservation()
    }

    func consumeToggle(during eventType: NSEvent.EventType?) -> Bool {
        guard state.consumeToggle(during: eventType) else { return false }
        removeObservation()
        return true
    }

    func handleMonitoredEvent(_ eventType: NSEvent.EventType) {
        switch eventType {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            cancel()
        default:
            guard state.isPendingMouseUp(eventType) else { return }
            // SwiftUI runs the Button action later in this same mouse-up dispatch.
            DispatchQueue.main.async { [weak self] in
                self?.cancel()
            }
        }
    }

    func cancel() {
        state.cancel()
        removeObservation()
    }

    isolated deinit {
        cancel()
    }

    private func installObservation() {
        eventMonitor = addEventMonitor(
            [
                .leftMouseDown, .rightMouseDown, .otherMouseDown,
                .leftMouseUp, .rightMouseUp, .otherMouseUp,
            ]
        ) { [weak self] event in
            self?.handleMonitoredEvent(event.type)
            return event
        }
        applicationResignObserver = notificationCenter.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cancel()
            }
        }
    }

    private func removeObservation() {
        if let eventMonitor {
            removeEventMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        if let applicationResignObserver {
            notificationCenter.removeObserver(applicationResignObserver)
            self.applicationResignObserver = nil
        }
    }
}
