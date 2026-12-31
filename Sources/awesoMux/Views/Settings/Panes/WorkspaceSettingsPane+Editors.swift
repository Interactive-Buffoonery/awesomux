import AppKit
import AwesoMuxConfig
import DesignSystem
import SwiftUI
import UniformTypeIdentifiers

extension WorkspaceSettingsPane {

    // Symbol + color so the warning doesn't rely on color alone: the feature is
    // on but nothing was found to open with, so the titlebar control disables
    // itself until an editor is installed.
    var noEditorsInstalledWarning: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .accessibilityHidden(true)
            Text("No supported editors are installed. Install one, or add it below, for the Open control to work.")
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
        .foregroundStyle(Color.awesoMux.text2)
        .frame(maxWidth: Self.listMaxWidth, alignment: .leading)
    }

    static let listMaxWidth: CGFloat = 360
    static let listMaxHeight: CGFloat = 180
    static let rowHeight: CGFloat = 34

    @ViewBuilder
    var idePriorityControl: some View {
        VStack(alignment: .leading, spacing: 10) {
            if orderedInstalledIDEs.isEmpty {
                Text("No editors added yet")
                    .awFont(AwFont.Interface.label)
                    .foregroundStyle(Color.awesoMux.text3)
                    .frame(maxWidth: Self.listMaxWidth, alignment: .leading)
            } else {
                VStack(spacing: 0) {
                    ForEach(orderedInstalledIDEs, id: \.bundleIdentifier) { ide in
                        draggableRow(ide)
                    }
                }
                .frame(maxWidth: Self.listMaxWidth, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: AwRadius.button)
                        .fill(Color.awesoMux.surface.elevated)
                        .overlay(
                            RoundedRectangle(cornerRadius: AwRadius.button)
                                .stroke(Color.awesoMux.border, lineWidth: 0.5)
                        )
                )
            }

            Button {
                addEditor()
            } label: {
                Label("Add Editor…", systemImage: "plus")
            }
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func draggableRow(_ ide: InstalledIDE) -> some View {
        let index = orderedInstalledIDEs.firstIndex { $0.bundleIdentifier == ide.bundleIdentifier } ?? 0
        let isDefault = index == 0

        VStack(spacing: 0) {
            if index > 0 {
                Rectangle()
                    .fill(Color.awesoMux.border)
                    .frame(height: 0.5)
            }
            ideRow(ide, isDefault: isDefault)
        }
        .opacity(ideReorder.draggingBundleID == ide.bundleIdentifier ? 0.4 : 1)
        .overlay(alignment: .leading) {
            IDEPriorityDragSource(bundleID: ide.bundleIdentifier, image: NSWorkspace.shared.icon(forFile: ide.applicationURL.path)) {
                let id = ideReorder.begin(
                    bundleID: ide.bundleIdentifier,
                    order: orderedInstalledIDEs.map(\.bundleIdentifier),
                    priority: idePriority
                )
                return {
                    ideReorder.end(id: id, currentPriority: idePriority, commit: commitOrder)
                }
            }
            // Force the source view to fill the row: an NSViewRepresentable
            // in an `.overlay` can otherwise collapse to its intrinsic
            // (zero) size. Trailing padding leaves the remove button with SwiftUI.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.trailing, 32)
            .accessibilityHidden(true)
        }
        .onDrop(
            of: [IDEPriorityDragSource.contentType],
            delegate: IDEReorderDropDelegate(targetBundleID: ide.bundleIdentifier, session: ideReorder)
        )
    }

    private func ideRow(_ ide: InstalledIDE, isDefault: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 12))
                .foregroundStyle(Color.awesoMux.text3)
                .accessibilityHidden(true)

            Image(nsImage: NSWorkspace.shared.icon(forFile: ide.applicationURL.path))
                .resizable()
                .scaledToFit()
                .frame(width: 18, height: 18)
                .accessibilityHidden(true)

            Text(ide.displayName)
                .awFont(AwFont.Interface.label)
                .foregroundStyle(Color.awesoMux.text)
                .lineLimit(1)

            Spacer(minLength: 8)

            if isDefault {
                Text("Default")
                    .awFont(AwFont.Interface.meta)
                    .foregroundStyle(Color.awesoMux.text2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.awesoMux.surface.active, in: Capsule())
                    .accessibilityLabel("Default editor")
            }

            Button {
                removeEditor(ide)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.awesoMux.text3)
            }
            .buttonStyle(.plain)
            .help("Remove editor")
            .accessibilityLabel("Remove \(ide.displayName)")
        }
        .padding(.horizontal, 10)
        .frame(height: Self.rowHeight)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(isDefault ? "\(ide.displayName), default editor" : ide.displayName)
    }

    private func commitOrder(_ order: [String]) {
        ideReorder.cancel()
        appSettingsStore.workspaces.update { $0.defaultIDEPriority = order }
    }

    private func removeEditor(_ ide: InstalledIDE) {
        ideReorder.cancel()
        var order = orderedInstalledIDEs.map(\.bundleIdentifier)
        order.removeAll { $0 == ide.bundleIdentifier }
        commitOrder(order)
        // A known editor stays discoverable and reappears in allowlist order;
        // only a user-added custom app leaves the list entirely, so prune the
        // stale local entry now instead of waiting for the next refresh.
        let isKnown = InstalledIDEDiscovery.knownIDEs.contains { $0.bundleIdentifier == ide.bundleIdentifier }
        if !isKnown {
            installedIDEs.removeAll { $0.bundleIdentifier == ide.bundleIdentifier }
        }
    }

    private func addEditor() {
        ideReorder.cancel()
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.prompt = String(localized: "Add", comment: "Confirm button for the Add Editor file picker.")
        guard panel.runModal() == .OK,
            let url = panel.url,
            let bundleID = Bundle(url: url)?.bundleIdentifier
        else {
            return
        }
        // Append to the end of the explicit order, then let discovery pick the
        // app up on the next refresh. Dedupe keeps a re-add from stacking.
        var order = orderedInstalledIDEs.map(\.bundleIdentifier)
        if !order.contains(bundleID) {
            order.append(bundleID)
        }
        appSettingsStore.workspaces.update { $0.defaultIDEPriority = order }
        Task { await refreshInstalledIDEs() }
    }

    @MainActor
    func refreshInstalledIDEs() async {
        let extraBundleIdentifiers = idePriority
        installedIDEs = await Task.detached(priority: .utility) {
            InstalledIDEDiscovery.installed(extraBundleIdentifiers: extraBundleIdentifiers)
        }.value
    }
}

/// Hover changes only the draft; the AppKit source owns gesture termination.
private struct IDEReorderDropDelegate: DropDelegate {
    let targetBundleID: String
    let session: IDEReorderSession

    func validateDrop(info: DropInfo) -> Bool {
        session.draggingBundleID != nil
    }

    func dropEntered(info: DropInfo) {
        session.move(over: targetBundleID)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        session.draggingBundleID != nil
    }
}
