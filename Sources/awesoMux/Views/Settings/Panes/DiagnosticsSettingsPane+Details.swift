import AwesoMuxBridgeProtocol
import Charts
import DesignSystem
import SwiftUI

extension DiagnosticsSettingsPane {

    // MARK: - Diagnostic events

    var diagnosticEvents: some View {
        let matching = presentation.events.filtered(scope: issueScope, category: eventCategory)
        let visible = LocalDiagnosticEventSnapshot.visibleEvents(
            matching,
            limit: LocalDiagnosticEventSnapshot.maxVisibleEvents
        )
        let truncationNotice = LocalizedPluralStrings.diagnosticsShowingMatchingEvents(
            visible: visible.count,
            total: matching.count
        )
        return VStack(alignment: .leading, spacing: 0) {
            eventFilters
                .padding(12)

            eventMetrics
                .padding(.horizontal, 12)
                .padding(.bottom, 12)

            cardDivider

            if matching.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("No matching diagnostics")
                        .awFont(AwFont.Interface.label)
                        .foregroundStyle(Color.awesoMux.text)
                    Text("Try another filter or refresh the pane.")
                        .awFont(AwFont.Interface.meta)
                        .foregroundStyle(Color.awesoMux.text)
                }
                .padding(14)
                .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)

                cardDivider
            } else {
                if matching.count > visible.count {
                    Text(truncationNotice)
                        .awFont(AwFont.Interface.meta)
                        .foregroundStyle(Color.awesoMux.text)
                        .padding(.horizontal, 12)
                        .padding(.top, 10)
                        .padding(.bottom, 4)
                        .accessibilityLabel(truncationNotice)
                }
                // Plain VStack: this list sits inside SettingsShell's outer ScrollView,
                // so LazyVStack cannot virtualize (unbounded height). Cap is 100 rows.
                VStack(spacing: 0) {
                    ForEach(visible) { event in
                        eventRow(event)
                    }
                }
            }

            privacyFooter
                .padding(12)
        }
        .background(Color.awesoMux.surface.elevated, in: RoundedRectangle(cornerRadius: AwRadius.button))
        .overlay {
            RoundedRectangle(cornerRadius: AwRadius.button)
                .stroke(Color.awesoMux.border2, lineWidth: 0.5)
        }
        .padding(.top, 18)
    }

    private var eventFilters: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                issueScopePicker
                Spacer(minLength: 12)
                categoryPicker
            }
            VStack(alignment: .leading, spacing: 8) {
                issueScopePicker
                categoryPicker
            }
        }
    }

    private var issueScopePicker: some View {
        Picker("Event severity", selection: $issueScope) {
            ForEach(LocalDiagnosticIssueScope.allCases, id: \.self) { scope in
                Text(scope.displayName).tag(scope)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityLabel("Event severity")
        .fixedSize(horizontal: true, vertical: false)
    }

    private var categoryPicker: some View {
        AppDropdownPicker(
            title: String(localized: "Event category", comment: "Label for filtering diagnostic events by category"),
            selection: $eventCategory,
            options: [
                (
                    LocalDiagnosticCategory?.none,
                    String(localized: "All categories", comment: "Diagnostic event filter that includes every category")
                )
            ]
                + LocalDiagnosticCategory.allCases.map { (Optional($0), $0.displayName) }
        )
        .accessibilityLabel("Event category")
        .fixedSize(horizontal: true, vertical: false)
    }

    private var eventMetrics: some View {
        HStack(spacing: 0) {
            eventMetric(label: "Events", value: presentation.events.events.count, color: Color.awesoMux.accent)
            inlineDivider
            eventMetric(label: "Errors", value: presentation.events.errorCount)
            inlineDivider
            eventMetric(label: "Warnings", value: presentation.events.warningCount)
            inlineDivider
            eventMetric(
                label: "Malformed",
                value: presentation.events.malformedOrDroppedCount,
                accessibilityHint: String(
                    localized: "Count of malformed or oversized runtime event payloads ignored this launch",
                    comment: "VoiceOver hint for Diagnostics malformed-event count"
                )
            )
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func eventMetric(
        label: LocalizedStringKey,
        value: Int,
        color: Color = Color.awesoMux.text,
        accessibilityHint: String? = nil
    ) -> some View {
        let content = HStack(spacing: 5) {
            Text("\(value)")
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(color)
            Text(label)
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(Color.awesoMux.text)
        }
        .padding(.horizontal, 10)
        .accessibilityElement(children: .combine)

        if let accessibilityHint {
            content.accessibilityHint(accessibilityHint)
        } else {
            content
        }
    }

    private func eventRow(_ event: LocalDiagnosticEvent) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: eventIcon(event))
                .foregroundStyle(eventColor(event))
                .frame(width: 14)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(event.summary)
                    .awFont(AwFont.Interface.meta)
                    .foregroundStyle(Color.awesoMux.text)
                    .textSelection(.enabled)
                Text(
                    "\(event.severity.displayName) · \(event.category.displayName) · \(event.timestamp.formatted(date: .omitted, time: .standard))"
                )
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(Color.awesoMux.text)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.awesoMux.border).frame(height: 0.5)
        }
        .accessibilityElement(children: .combine)
    }

    private var privacyFooter: some View {
        Label(
            "Executable paths and session metadata may be sensitive. Review screenshots or copied text before sharing them.",
            systemImage: "hand.raised"
        )
        .awFont(AwFont.Interface.meta)
        .foregroundStyle(Color.awesoMux.text)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var cardDivider: some View {
        Rectangle()
            .fill(Color.awesoMux.border)
            .frame(height: 0.5)
    }

    var inlineDivider: some View {
        Rectangle()
            .fill(Color.awesoMux.border)
            .frame(width: 0.5, height: 24)
            .padding(.horizontal, 10)
    }

    func emptyCard(title: LocalizedStringKey, detail: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).awFont(AwFont.Interface.label).foregroundStyle(Color.awesoMux.text)
            Text(detail).awFont(AwFont.Interface.meta).foregroundStyle(Color.awesoMux.text)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.awesoMux.surface.elevated, in: RoundedRectangle(cornerRadius: AwRadius.button))
        .overlay {
            RoundedRectangle(cornerRadius: AwRadius.button)
                .stroke(Color.awesoMux.border, lineWidth: 0.5)
        }
    }
}
