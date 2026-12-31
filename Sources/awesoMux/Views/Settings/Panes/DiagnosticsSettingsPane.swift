import AwesoMuxBridgeProtocol
import Charts
import DesignSystem
import SwiftUI

struct DiagnosticsSettingsPane: View {
    static let relativeDateTimeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    @Environment(DiagnosticsModel.self) private var model
    @State private var historyWindow: DiagnosticsHistoryWindow = .fifteenMinutes
    @State var metric: DiagnosticsMetric = .cpu
    @State var issueScope: LocalDiagnosticIssueScope = .all
    @State var eventCategory: LocalDiagnosticCategory?
    @State var openGroups = Set<String>()
    @State var initializedDisclosureState = false

    var presentation: DiagnosticsPresentation { model.presentation }

    // MARK: - Page

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            localHeader
            refreshStatus

            SettingsSection(
                index: 1,
                title: String(localized: "Live processes", comment: "Diagnostics settings section title"),
                subtitle: String(
                    localized: "awesoMux, background sessions, shells, agents, and command-bridge daemons.",
                    comment: "Diagnostics settings section subtitle")
            ) {
                liveProcesses
            }

            SettingsSection(
                index: 2,
                title: String(localized: "Resource history", comment: "Diagnostics settings section title"),
                subtitle: String(
                    localized: "After Refresh, sampled every 30 seconds while this pane is visible.",
                    comment: "Diagnostics settings section subtitle")
            ) {
                resourceHistory
            }

            SettingsSection(
                index: 3,
                title: String(localized: "Diagnostic events", comment: "Diagnostics settings section title"),
                subtitle: String(
                    localized: "Runtime issues plus restore, configuration, and terminal outcomes from this launch.",
                    comment: "Diagnostics settings section subtitle")
            ) {
                diagnosticEvents
            }

        }
        .onAppear {
            model.startSampling()
        }
        .onDisappear { model.stopSampling() }
        .onChange(of: presentation.revision) {
            initializeDisclosuresIfNeeded()
        }
        .onChange(of: model.refreshState) { previous, current in
            announceRefreshStateChange(from: previous, to: current)
        }
        .onChange(of: issueScope) {
            announceMatchingEventCount()
        }
        .onChange(of: eventCategory) {
            announceMatchingEventCount()
        }
    }

    // MARK: - Header and refresh

    private var localHeader: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                localOnlyLabel
                freshnessLabel
                Spacer(minLength: 12)
                refreshButton
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    localOnlyLabel
                    freshnessLabel
                }
                refreshButton
            }
        }
        .padding(.bottom, 18)
    }

    private var localOnlyLabel: some View {
        Label("Local only", systemImage: "lock.shield")
            .awFont(AwFont.Mono.meta)
            .foregroundStyle(Color.awesoMux.text)
            .accessibilityHint("Diagnostics in this pane stay on this Mac.")
    }

    private var freshnessLabel: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            Text(freshnessText(at: context.date))
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(Color.awesoMux.text)
        }
    }

    private var refreshButton: some View {
        Button {
            Task { await model.refresh() }
        } label: {
            HStack(spacing: 6) {
                if model.refreshState == .refreshing {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .accessibilityHidden(true)
                }
                Text(
                    model.refreshState == .refreshing
                        ? String(localized: "Refreshing", comment: "Diagnostics refresh button busy state")
                        : String(localized: "Refresh all", comment: "Diagnostics refresh button"))
            }
        }
        .disabled(model.refreshState == .refreshing)
        .accessibilityHint("Collects a fresh process sample and shows the newest local events.")
    }

    @ViewBuilder
    private var refreshStatus: some View {
        switch model.refreshState {
        case .idle, .refreshing:
            EmptyView()
        case .partial:
            statusBanner(
                icon: "exclamationmark.triangle",
                text: String(
                    localized: "Session daemons could not be listed. App process data is current.",
                    comment: "Diagnostics partial refresh status"),
                color: Color.awesoMux.peach
            )
        case let .failed(lastSuccess):
            statusBanner(
                icon: "xmark.octagon",
                text: lastSuccess == nil
                    ? String(
                        localized: "Process data could not be collected. Try refreshing again.",
                        comment: "Diagnostics failed refresh status")
                    : String(
                        localized: "Refresh failed. The last successful process snapshot is still shown.",
                        comment: "Diagnostics failed refresh status"),
                color: Color.awesoMux.red
            )
        }
    }

    private func statusBanner(icon: String, text: String, color: Color) -> some View {
        Label(text, systemImage: icon)
            .awFont(AwFont.Interface.meta)
            .foregroundStyle(Color.awesoMux.text)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: AwRadius.button))
            .overlay {
                RoundedRectangle(cornerRadius: AwRadius.button)
                    .stroke(color.opacity(0.45), lineWidth: 0.5)
            }
            .padding(.bottom, 18)
    }
}

extension DiagnosticsSettingsPane {

    // MARK: - Resource history

    private var resourceHistory: some View {
        let projection = presentation.history.projection(
            metric: metric,
            window: historyWindow.duration,
            now: chartNow
        )
        return resourceHistoryCard(projection)
            .padding(.top, 18)
    }

    private func resourceHistoryCard(_ projection: DiagnosticsHistoryProjection) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    Text("\(metric.displayName) usage")
                        .awFont(AwFont.Interface.label)
                        .foregroundStyle(Color.awesoMux.text)
                    Spacer(minLength: 12)
                    metricPicker
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("\(metric.displayName) usage")
                        .awFont(AwFont.Interface.label)
                        .foregroundStyle(Color.awesoMux.text)
                    metricPicker
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)

            historyWindowPicker
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 12)

            cardDivider

            historyMetrics(projection.summary)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

            cardDivider

            historyChart(projection)
                .padding(14)
        }
        .background(Color.awesoMux.surface.elevated, in: RoundedRectangle(cornerRadius: AwRadius.button))
        .overlay {
            RoundedRectangle(cornerRadius: AwRadius.button)
                .stroke(Color.awesoMux.border2, lineWidth: 0.5)
        }
    }

    private var historyWindowPicker: some View {
        Picker("History window", selection: $historyWindow) {
            ForEach(DiagnosticsHistoryWindow.allCases) { window in
                Text(window.compactLabel)
                    .accessibilityLabel(window.accessibilityLabel)
                    .tag(window)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityLabel("History window")
        .fixedSize(horizontal: true, vertical: false)
    }

    private var metricPicker: some View {
        Picker("Chart metric", selection: $metric) {
            ForEach(DiagnosticsMetric.allCases, id: \.self) { metric in
                Text(metric.displayName).tag(metric)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityLabel("Chart metric")
        .fixedSize(horizontal: true, vertical: false)
    }

    private func historyMetrics(_ summary: DiagnosticsHistorySummary) -> some View {
        let hasSamples = summary.sampleCount > 0
        let emptyValue = String(
            localized: "Unavailable",
            comment: "Diagnostics history metric with no samples yet"
        )
        return HStack(spacing: 0) {
            historyMetric(label: "Current", value: hasSamples ? historyValue(summary.current) : emptyValue)
            inlineDivider
            historyMetric(label: "Average", value: hasSamples ? historyValue(summary.average) : emptyValue)
            inlineDivider
            historyMetric(label: "Peak", value: hasSamples ? historyValue(summary.peak) : emptyValue)
            inlineDivider
            historyMetric(
                label: "Trend",
                value: hasSamples
                    ? summary.trend.displayName
                    : String(localized: "Collecting", comment: "Diagnostics history state")
            )
        }
    }

    private func historyMetric(label: LocalizedStringKey, value: String) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(Color.awesoMux.text)
                .lineLimit(1)
            Text(value)
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(Color.awesoMux.text)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func historyChart(_ projection: DiagnosticsHistoryProjection) -> some View {
        if projection.samples.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("History is collecting")
                    .awFont(AwFont.Interface.label)
                    .foregroundStyle(Color.awesoMux.text)
                Text("Select Refresh all to begin; samples continue while this pane is visible.")
                    .awFont(AwFont.Interface.meta)
                    .foregroundStyle(Color.awesoMux.text)
            }
            .frame(maxWidth: .infinity, minHeight: 80, alignment: .leading)
        } else {
            Chart(projection.samples) { sample in
                BarMark(
                    x: .value("Time", sample.timestamp),
                    y: .value(metric.displayName, chartValue(sample))
                )
                .foregroundStyle(metric == .cpu ? Color.awesoMux.accent : Color.awesoMux.teal)
            }
            .chartXAxis(.hidden)
            .chartYAxis {
                AxisMarks(position: .leading) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                        .foregroundStyle(Color.awesoMux.border)
                    AxisValueLabel {
                        if let value = value.as(Double.self) {
                            if metric == .cpu {
                                Text(value.formatted(.number.precision(.fractionLength(0))))
                            } else {
                                Text(
                                    "\(value.formatted(.number.precision(.fractionLength(0)))) MB"
                                )
                            }
                        }
                    }
                }
            }
            .frame(height: 176)
            // Chart is decorative; Current/Average/Peak/Trend above carry meaning (design).
            .accessibilityHidden(true)
        }
    }
}
