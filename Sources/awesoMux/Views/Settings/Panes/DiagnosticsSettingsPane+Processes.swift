import AwesoMuxBridgeProtocol
import Charts
import DesignSystem
import SwiftUI

extension DiagnosticsSettingsPane {

    // MARK: - Live processes

    @ViewBuilder
    var liveProcesses: some View {
        if let snapshot = presentation.processSnapshot {
            VStack(alignment: .leading, spacing: 10) {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 118), spacing: 8)],
                    spacing: 8
                ) {
                    metricCard(label: "Child processes", value: "\(snapshot.childProcessCount)")
                    metricCard(label: "Aggregate CPU", value: percent(snapshot.aggregateCPUPercent))
                    metricCard(label: "Resident memory", value: bytes(snapshot.aggregateResidentBytes))
                    metricCard(label: "awesoMux PID", value: "\(snapshot.appPID)")
                }

                Text(
                    String(
                        localized: "CPU is measured per core: 100% = one fully used core, 200% = two.",
                        comment: "Explanation of CPU percentages in Diagnostics"
                    )
                )
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(Color.awesoMux.text2)
                .fixedSize(horizontal: false, vertical: true)

                if !snapshot.appProcesses.isEmpty {
                    let cpuPercent = snapshot.appProcesses.reduce(0) { $0 + $1.cpuPercent }
                    let residentBytes = snapshot.appProcesses.reduce(0) { $0 + $1.residentBytes }
                    processDisclosure(
                        key: "app",
                        title: String(localized: "awesoMux runtime", comment: "Diagnostics app process group"),
                        processes: snapshot.appProcesses,
                        cpuPercent: cpuPercent,
                        residentBytes: residentBytes
                    )
                }

                ForEach(snapshot.groups) { group in
                    processDisclosure(
                        key: group.id.rawValue,
                        title: group.title,
                        processes: group.processes,
                        cpuPercent: group.cpuPercent,
                        residentBytes: group.residentBytes
                    )
                }
            }
            .padding(.top, 18)
        } else {
            emptyCard(
                title: "No process snapshot yet",
                detail: "Refresh to collect local CPU and memory data."
            )
            .padding(.top, 18)
        }
    }

    private func metricCard(label: LocalizedStringKey, value: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label)
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(Color.awesoMux.text)
            Text(value)
                .awFont(AwFont.Mono.body)
                .fontWeight(.semibold)
                .foregroundStyle(Color.awesoMux.text)
                .monospacedDigit()
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 62, alignment: .leading)
        .background(Color.awesoMux.surface.elevated, in: RoundedRectangle(cornerRadius: AwRadius.button))
        .overlay {
            RoundedRectangle(cornerRadius: AwRadius.button)
                .stroke(Color.awesoMux.border2, lineWidth: 0.5)
        }
        .accessibilityElement(children: .combine)
    }

    private func processDisclosure(
        key: String,
        title: String,
        processes: [DiagnosticsProcess],
        cpuPercent: Double,
        residentBytes: Int64
    ) -> some View {
        DisclosureGroup(isExpanded: disclosureBinding(key)) {
            processTable(processes)
                .padding(.top, 8)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: key == "app" ? "macwindow" : "terminal")
                    .foregroundStyle(Color.awesoMux.text)
                    .accessibilityHidden(true)
                Text(title)
                    .awFont(AwFont.Interface.label)
                    .foregroundStyle(Color.awesoMux.text)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(
                    processGroupSubtitle(
                        count: processes.count,
                        cpuPercent: cpuPercent,
                        residentBytes: residentBytes
                    )
                )
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(Color.awesoMux.text)
                .monospacedDigit()
            }
        }
        .padding(10)
        .background(Color.awesoMux.surface.elevated, in: RoundedRectangle(cornerRadius: AwRadius.button))
        .overlay {
            RoundedRectangle(cornerRadius: AwRadius.button)
                .stroke(Color.awesoMux.border, lineWidth: 0.5)
        }
        .accessibilityLabel(title)
        .accessibilityValue(
            processGroupAccessibilityValue(
                count: processes.count,
                cpuPercent: cpuPercent,
                residentBytes: residentBytes
            ))
    }

    private func processTable(_ processes: [DiagnosticsProcess]) -> some View {
        ScrollView(.horizontal, showsIndicators: true) {
            VStack(spacing: 0) {
                ProcessTableRow(
                    kind: String(localized: "Type", comment: "Diagnostics process table column"),
                    name: String(localized: "Name", comment: "Diagnostics process table column"),
                    pid: String(localized: "PID", comment: "Diagnostics process table column"),
                    cpu: String(localized: "CPU", comment: "Diagnostics process table column"),
                    memory: String(localized: "Memory", comment: "Diagnostics process table column"),
                    executable: String(localized: "Executable", comment: "Diagnostics process table column"),
                    isHeader: true
                )
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                ForEach(processes) { process in
                    ProcessTableRow(
                        kind: process.kind.displayName,
                        name: process.name,
                        pid: "\(process.pid)",
                        cpu: percent(process.cpuPercent),
                        memory: bytes(process.residentBytes),
                        executable: process.executablePath,
                        systemImage: process.kind.systemImage
                    )
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(
                        String(
                            localized:
                                "\(process.kind.displayName), \(process.name), PID \(process.pid), CPU \(percent(process.cpuPercent)), memory \(bytes(process.residentBytes)), executable \(process.executablePath)",
                            comment: "VoiceOver summary for a Diagnostics process row"
                        )
                    )
                }
            }
            .frame(minWidth: 760, alignment: .leading)
        }
    }

    private struct ProcessTableRow: View {
        let kind: String
        let name: String
        let pid: String
        let cpu: String
        let memory: String
        let executable: String
        var systemImage: String?
        var isHeader = false

        var body: some View {
            HStack(spacing: 12) {
                HStack(spacing: 5) {
                    if let systemImage {
                        Image(systemName: systemImage)
                            .frame(width: 13)
                            .accessibilityHidden(true)
                    }
                    Text(kind)
                }
                .frame(width: 82, alignment: .leading)
                Text(name).frame(width: 100, alignment: .leading)
                Text(pid).frame(width: 58, alignment: .trailing)
                Text(cpu).frame(width: 68, alignment: .trailing)
                Text(memory).frame(width: 82, alignment: .trailing)
                Text(executable)
                    .frame(width: 300, alignment: .leading)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            .awFont(isHeader ? AwFont.Mono.kicker : AwFont.Mono.meta)
            .foregroundStyle(Color.awesoMux.text)
            .padding(.vertical, 7)
            .padding(.horizontal, 8)
            .background(isHeader ? Color.awesoMux.surface.chrome : Color.clear)
            .overlay(alignment: .bottom) {
                Rectangle().fill(Color.awesoMux.border).frame(height: 0.5)
            }
        }
    }
}
