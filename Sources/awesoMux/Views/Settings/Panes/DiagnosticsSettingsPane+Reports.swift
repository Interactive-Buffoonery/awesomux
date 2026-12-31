import AwesoMuxBridgeProtocol
import Charts
import DesignSystem
import SwiftUI

extension DiagnosticsSettingsPane {

    // MARK: - Presentation helpers

    var chartNow: Date {
        presentation.checkedAt ?? presentation.history.samples.last?.timestamp ?? Date()
    }

    func chartValue(_ sample: DiagnosticsHistorySample) -> Double {
        metric == .cpu ? sample.cpuPercent : Double(sample.residentBytes) / 1_048_576
    }

    func historyValue(_ value: Double) -> String {
        metric == .cpu ? percent(value) : bytes(Int64(value))
    }

    func processGroupSubtitle(count: Int, cpuPercent: Double, residentBytes: Int64) -> String {
        "\(count) · \(percent(cpuPercent)) · \(bytes(residentBytes))"
    }

    func processGroupAccessibilityValue(count: Int, cpuPercent: Double, residentBytes: Int64) -> String {
        let processCount = LocalizedPluralStrings.diagnosticsProcesses(count: count)
        return String(
            localized: "\(processCount). Aggregate CPU: \(percent(cpuPercent)). Resident memory: \(bytes(residentBytes)).",
            comment: "VoiceOver value for an expandable Diagnostics process group"
        )
    }

    func disclosureBinding(_ key: String) -> Binding<Bool> {
        Binding(
            get: { openGroups.contains(key) },
            set: { isOpen in
                if isOpen { openGroups.insert(key) } else { openGroups.remove(key) }
            }
        )
    }

    func initializeDisclosuresIfNeeded() {
        guard !initializedDisclosureState,
            let snapshot = presentation.processSnapshot
        else { return }
        if let selected = snapshot.groups.first(where: \.isSelected) ?? snapshot.groups.first {
            openGroups = [selected.id.rawValue]
        } else if !snapshot.appProcesses.isEmpty {
            openGroups = ["app"]
        }
        initializedDisclosureState = true
    }

    func freshnessText(at date: Date) -> String {
        guard let checkedAt = presentation.checkedAt else {
            return String(localized: "Not checked yet", comment: "Diagnostics freshness")
        }
        let seconds = max(0, Int(date.timeIntervalSince(checkedAt)))
        if seconds < 5 {
            return String(localized: "Checked just now", comment: "Diagnostics freshness")
        }
        return String(
            localized: "Checked \(relativeTime(from: checkedAt, to: date))",
            comment: "Diagnostics freshness using a localized relative time"
        )
    }

    func percent(_ value: Double) -> String {
        value.formatted(
            .percent
                .scale(1)
                .precision(.fractionLength(1))
        )
    }

    func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .memory)
    }

    private func relativeTime(from date: Date, to referenceDate: Date) -> String {
        Self.relativeDateTimeFormatter.localizedString(for: date, relativeTo: referenceDate)
    }

    func announceRefreshStateChange(
        from previous: DiagnosticsRefreshState,
        to current: DiagnosticsRefreshState
    ) {
        // Manual refresh completion.
        if previous == .refreshing, current != .refreshing {
            announceRefreshCompletion(current)
            return
        }
        // Timed sample recovery: banner cleared or degraded without passing through refreshing.
        if case .failed = previous {
            switch current {
            case .idle:
                TerminalAccessibilityAnnouncer.announce(
                    String(
                        localized: "Diagnostics sampling recovered. Process data is current.",
                        comment: "VoiceOver when a timed sample clears a failed Diagnostics banner"
                    )
                )
            case .partial:
                TerminalAccessibilityAnnouncer.announce(
                    String(
                        localized: "Diagnostics sampling recovered. Process data is current. Session daemons could not be listed.",
                        comment: "VoiceOver when a timed sample clears a failed banner into partial"
                    )
                )
            case .failed, .refreshing:
                break
            }
            return
        }
        if case .idle = previous, case .partial = current {
            TerminalAccessibilityAnnouncer.announce(
                String(
                    localized: "Diagnostics sampling is partial. Session daemons could not be listed.",
                    comment: "VoiceOver when a timed sample discovers daemon list unavailability"
                )
            )
            return
        }
        if case .partial = previous, case .idle = current {
            TerminalAccessibilityAnnouncer.announce(
                String(
                    localized: "Diagnostics sampling recovered. Session daemons are listed again.",
                    comment: "VoiceOver when timed rediscovery clears a partial Diagnostics banner"
                )
            )
        }
    }

    private func announceRefreshCompletion(_ state: DiagnosticsRefreshState) {
        let message: String
        switch state {
        case .idle:
            let processCount = presentation.processSnapshot?.aggregateProcessCount ?? 0
            let processes = LocalizedPluralStrings.diagnosticsProcesses(count: processCount)
            let events = LocalizedPluralStrings.diagnosticsEvents(count: presentation.events.events.count)
            message = String(
                localized: "Diagnostics refreshed. \(processes). \(events).",
                comment: "VoiceOver announcement after refreshing Diagnostics"
            )
        case .partial:
            message = String(
                localized: "Diagnostics partially refreshed. Session daemons could not be listed.",
                comment: "VoiceOver announcement after a partial Diagnostics refresh"
            )
        case let .failed(lastSuccess):
            message =
                lastSuccess == nil
                ? String(
                    localized: "Diagnostics refresh failed. Process data could not be collected.",
                    comment: "VoiceOver announcement after a failed Diagnostics refresh with no prior snapshot"
                )
                : String(
                    localized: "Diagnostics refresh failed. The last successful snapshot remains visible.",
                    comment: "VoiceOver announcement after a failed Diagnostics refresh that kept last-good data"
                )
        case .refreshing:
            return
        }
        TerminalAccessibilityAnnouncer.announce(message)
    }

    func announceMatchingEventCount() {
        let matching = presentation.events.filtered(scope: issueScope, category: eventCategory)
        let visibleCount = min(matching.count, LocalDiagnosticEventSnapshot.maxVisibleEvents)
        if matching.count > visibleCount {
            TerminalAccessibilityAnnouncer.announce(
                LocalizedPluralStrings.diagnosticsShowingMatchingEvents(
                    visible: visibleCount,
                    total: matching.count
                )
            )
        } else {
            TerminalAccessibilityAnnouncer.announce(
                LocalizedPluralStrings.diagnosticsMatchingEvents(count: matching.count)
            )
        }
    }

    // MARK: - Event styling

    func eventIcon(_ event: LocalDiagnosticEvent) -> String {
        switch event.severity {
        case .info: "info.circle"
        case .warning: "exclamationmark.triangle"
        case .error: "xmark.octagon"
        }
    }

    func eventColor(_ event: LocalDiagnosticEvent) -> Color {
        switch event.severity {
        case .info: Color.awesoMux.sky
        case .warning: Color.awesoMux.peach
        case .error: Color.awesoMux.red
        }
    }
}
