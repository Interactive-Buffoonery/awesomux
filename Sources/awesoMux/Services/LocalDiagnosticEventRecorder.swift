import Foundation

@MainActor
final class LocalDiagnosticEventRecorder {
    private var events: [LocalDiagnosticEvent] = []
    private var firstRetainedIndex = 0
    private let retention: TimeInterval
    private let maximumEntries: Int

    init(retention: TimeInterval = 3_600, maximumEntries: Int = 500) {
        self.retention = retention
        self.maximumEntries = maximumEntries
    }

    func record(_ input: LocalDiagnosticEventInput, at timestamp: Date = Date()) {
        let presentation = Self.presentation(for: input)
        events.append(
            LocalDiagnosticEvent(
                id: UUID(),
                timestamp: timestamp,
                severity: presentation.severity,
                category: presentation.category,
                summary: presentation.summary,
                isMalformedOrDropped: presentation.isMalformedOrDropped
            ))
        prune(now: timestamp)
    }

    func snapshot(now: Date = Date()) -> LocalDiagnosticEventSnapshot {
        prune(now: now)
        return LocalDiagnosticEventSnapshot(events: Array(events[firstRetainedIndex...]))
    }

    func removeExpiredEvents(at date: Date = Date()) {
        prune(now: date)
    }

    private func prune(now: Date) {
        let cutoff = now.addingTimeInterval(-retention)
        while firstRetainedIndex < events.count,
            events[firstRetainedIndex].timestamp < cutoff
        {
            firstRetainedIndex += 1
        }
        let retainedCount = events.count - firstRetainedIndex
        if retainedCount > maximumEntries {
            firstRetainedIndex += retainedCount - maximumEntries
        }
        if firstRetainedIndex >= 256,
            firstRetainedIndex * 2 >= events.count
        {
            events.removeFirst(firstRetainedIndex)
            firstRetainedIndex = 0
        }
    }

    private struct Presentation {
        let severity: LocalDiagnosticSeverity
        let category: LocalDiagnosticCategory
        let summary: String
        let isMalformedOrDropped: Bool
    }

    private static func terminalInfo(_ summary: String) -> Presentation {
        Presentation(severity: .info, category: .terminal, summary: summary, isMalformedOrDropped: false)
    }

    private static func presentation(
        for input: LocalDiagnosticEventInput
    ) -> Presentation {
        switch input {
        case .runtimeEventRejected:
            let summary = String(localized: "Malformed runtime event was ignored", comment: "Diagnostics event summary")
            return Presentation(severity: .warning, category: .runtime, summary: summary, isMalformedOrDropped: true)
        case .runtimeEventsDropped:
            let summary = String(localized: "Oversized runtime event data was dropped", comment: "Diagnostics event summary")
            return Presentation(severity: .warning, category: .runtime, summary: summary, isMalformedOrDropped: true)
        case .runtimeEventFileUnavailable:
            let summary = String(localized: "Runtime event file could not be read safely", comment: "Diagnostics event summary")
            return Presentation(severity: .error, category: .runtime, summary: summary, isMalformedOrDropped: false)
        case .configurationReloaded(let trigger): return reloadPresentation(trigger)
        case .configurationRejected(let trigger): return rejectionPresentation(trigger)
        case .configurationReset:
            let summary = String(localized: "Configuration was reset after the file was removed", comment: "Diagnostics event summary")
            return Presentation(severity: .warning, category: .configuration, summary: summary, isMalformedOrDropped: false)
        case .configurationResetRejected:
            let summary = String(
                localized: "Configuration could not be reset after the file was removed", comment: "Diagnostics event summary")
            return Presentation(severity: .error, category: .configuration, summary: summary, isMalformedOrDropped: false)
        case .restoreArchived, .restoreSanitized:
            return restorePresentation(archived: input == .restoreArchived)
        case .terminalReady, .terminalReloaded, .terminalFailed:
            return terminalPresentation(input)
        case .processSamplingFailed:
            let summary = String(localized: "Process resource sample was unavailable", comment: "Diagnostics event summary")
            return Presentation(severity: .warning, category: .runtime, summary: summary, isMalformedOrDropped: false)
        }
    }

    private static func restorePresentation(archived: Bool) -> Presentation {
        if archived {
            let summary = String(
                localized: "Saved workspaces could not be decoded; the original snapshot was archived", comment: "Diagnostics event summary"
            )
            return Presentation(severity: .error, category: .restore, summary: summary, isMalformedOrDropped: false)
        }
        let summary = String(
            localized: "Unsafe saved workspace fields were sanitized during restore", comment: "Diagnostics event summary")
        return Presentation(severity: .warning, category: .restore, summary: summary, isMalformedOrDropped: false)
    }
    private static func terminalPresentation(_ input: LocalDiagnosticEventInput) -> Presentation {
        if input == .terminalReady {
            return terminalInfo(String(localized: "Terminal runtime initialized", comment: "Diagnostics event summary"))
        }
        if input == .terminalReloaded {
            return terminalInfo(String(localized: "Terminal runtime reloaded", comment: "Diagnostics event summary"))
        }
        let summary = String(localized: "Terminal runtime failed to initialize", comment: "Diagnostics event summary")
        return Presentation(severity: .error, category: .terminal, summary: summary, isMalformedOrDropped: false)
    }
    private static func reloadPresentation(_ trigger: LocalDiagnosticConfigurationTrigger) -> Presentation {
        switch trigger {
        case .manual:
            let summary = String(localized: "Manual configuration reload succeeded", comment: "Diagnostics event summary")
            return Presentation(severity: .info, category: .configuration, summary: summary, isMalformedOrDropped: false)
        case .watcher:
            let summary = String(localized: "File watcher configuration reload succeeded", comment: "Diagnostics event summary")
            return Presentation(severity: .info, category: .configuration, summary: summary, isMalformedOrDropped: false)
        }
    }
    private static func rejectionPresentation(_ trigger: LocalDiagnosticConfigurationTrigger) -> Presentation {
        switch trigger {
        case .manual:
            let summary = String(localized: "Manual configuration reload was rejected", comment: "Diagnostics event summary")
            return Presentation(severity: .error, category: .configuration, summary: summary, isMalformedOrDropped: false)
        case .watcher:
            let summary = String(localized: "File watcher configuration reload was rejected", comment: "Diagnostics event summary")
            return Presentation(severity: .error, category: .configuration, summary: summary, isMalformedOrDropped: false)
        }
    }
}
