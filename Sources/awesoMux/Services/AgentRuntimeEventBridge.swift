import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Darwin
import Foundation
import os

@MainActor
final class AgentRuntimeEventBridge {
    static let maximumEventFileByteCount: UInt64 = 1 * 1024 * 1024
    static let staleEventFileAge: TimeInterval = 24 * 60 * 60
    static let sourceRetryBaseDelay = Duration.milliseconds(250)
    static let sourceRetryMaximumDelay = Duration.seconds(30)
    static let logger = Logger(subsystem: "awesomux.agent", category: "runtime-event-bridge")
    let diagnosticEventHandler: (LocalDiagnosticEventInput) -> Void
    let initialSnapshotInterposer: ((URL) -> Void)?

    enum InitialSnapshotState {
        case pending
        case captured(AgentRuntimeEventFile.Generation, AgentRuntimeEvent?)
        case complete
    }

    final class Watch {
        let fileURL: URL
        let applyEvent: (AgentRuntimeEvent) -> Void
        var offset: UInt64
        var trailingFragment: Data
        var source: DispatchSourceFileSystemObject?
        var hasLoggedSourceFailure: Bool
        var needsDrainRetry: Bool
        var inode: ino_t
        var initialSnapshotState: InitialSnapshotState

        init(fileURL: URL, applyEvent: @escaping (AgentRuntimeEvent) -> Void) {
            self.fileURL = fileURL
            self.applyEvent = applyEvent
            self.offset = 0
            self.trailingFragment = Data()
            self.source = nil
            self.hasLoggedSourceFailure = false
            self.needsDrainRetry = false
            self.inode = 0
            self.initialSnapshotState = .pending
        }
    }

    var watches: [TerminalPane.ID: Watch] = [:]
    var sourceRetryTask: Task<Void, Never>?
    var sourceRetryAttempt = 0
    var isAppActive: Bool = true
    var activationObservers: [NSObjectProtocol] = []
    let notificationCenter: NotificationCenter
    let runtimeEventsDirectoryURLOverride: URL?

    init(
        notificationCenter: NotificationCenter = .default,
        initialIsAppActive: Bool? = nil,
        runtimeEventsDirectoryURL: URL? = nil,
        initialSnapshotInterposer: ((URL) -> Void)? = nil,
        diagnosticEventHandler: @escaping (LocalDiagnosticEventInput) -> Void = { _ in }
    ) {
        self.notificationCenter = notificationCenter
        self.runtimeEventsDirectoryURLOverride = runtimeEventsDirectoryURL
        self.initialSnapshotInterposer = initialSnapshotInterposer
        self.diagnosticEventHandler = diagnosticEventHandler
        sweepStaleEventFiles()
        observeActivationState(initialIsAppActive: initialIsAppActive)
    }

    /// Swift 6 `isolated deinit` so cleanup runs on the MainActor and can
    /// safely touch `watches` / `activationObservers`. Bridge is intended
    /// to live for the app's lifetime today, but tests and future
    /// per-window scopes need a real release contract.
    isolated deinit {
        for token in activationObservers {
            notificationCenter.removeObserver(token)
        }
        activationObservers.removeAll()
        sourceRetryTask?.cancel()
        sourceRetryTask = nil
        for watch in watches.values {
            tearDownSource(for: watch)
        }
        watches.removeAll()
    }

    func environment(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        enabledFileDropSources: Set<AgentRuntimeSource>,
        applyEvent: @escaping (AgentRuntimeEvent) -> Void
    ) -> AgentRuntimeEnvironment {
        // Guard against double-installation: replacing a watch without
        // tearing down its dispatch source would orphan the source and leak
        // the FD owned by the cancel handler.
        if watches[paneID] != nil {
            stopWatching(paneID: paneID)
        }

        let fileURL = eventFileURL(for: paneID)
        touchEventFile(at: fileURL)

        let watch = Watch(
            fileURL: fileURL,
            applyEvent: applyEvent
        )
        watches[paneID] = watch
        // If startSource fails the watch stays in `watches` with `source ==
        // nil` so the helper still writes to a real file at the advertised
        // path. A cancellable backoff retries source creation while activation
        // remains an immediate recovery edge, picking up buffered events in
        // either case. Without this a transient EMFILE / permission blip would
        // silence the pane and the previously-running helper would have
        // nowhere observable to write.
        startSource(for: paneID)

        return AgentRuntimeEnvironment(
            sessionID: sessionID,
            paneID: paneID,
            eventFileURL: fileURL,
            enabledFileDropSources: enabledFileDropSources
        )
    }

    func stopWatching(paneID: TerminalPane.ID) {
        guard let watch = watches.removeValue(forKey: paneID) else {
            return
        }
        tearDownSource(for: watch)
        deleteEventFile(at: watch.fileURL)
        cancelSourceRetryIfUnneeded()
    }

    func stopWatchingAll() {
        let snapshot = Array(watches.values)
        watches.removeAll()
        for watch in snapshot {
            tearDownSource(for: watch)
            deleteEventFile(at: watch.fileURL)
        }
        cancelSourceRetryIfUnneeded()
    }

    func drainRuntimeEventsForTesting(paneID: TerminalPane.ID) {
        pollRuntimeEvents(paneID: paneID)
    }

    func retrySourceForTesting(paneID: TerminalPane.ID) {
        startSource(for: paneID)
    }
}
