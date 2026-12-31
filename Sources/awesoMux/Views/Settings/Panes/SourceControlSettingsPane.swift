import AppKit
import DesignSystem
import SwiftUI

struct SourceControlSettingsPane: View {
    @Environment(SettingsSectionRequest.self) private var sectionRequest
    let catalog = SourceControlProfiles.shared
    @State var selection: UUID?
    @State private var editor: SourceControlProfileEditor.Selection?
    @State var pendingRemoval: SourceControlProfile?
    @State var pendingTest: SourceControlProfile?
    @State var testedAccount: ForgeAccount?
    @State var testedProfile: SourceControlProfile?
    @State var copiedPromptFor: UUID?
    @State var remote = ""
    @State var route: RoutePreview?
    @State var error: String?
    @State var quota: (profile: SourceControlProfile, status: ForgeBudget.QuotaStatus)?

    struct RoutePreview {
        let generation: UUID
        let remote: String
        let message: String
    }

    private func handleRequestedHost() {
        guard editor == nil, let host = sectionRequest.sourceControlHost else { return }
        sectionRequest.sourceControlHost = nil
        guard catalog.loadError == nil else { return }
        if let profile = catalog.profiles.first(where: { $0.host == host }) {
            selection = profile.id
            clearTest()
        } else {
            editor = .init(original: nil, host: host)
        }
    }

    var selected: SourceControlProfile? {
        catalog.profiles.first { $0.id == selection } ?? catalog.profiles.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection(index: 1, title: String(localized: "Connections")) {
                if let loadError = catalog.loadError {
                    status(loadError.localizedDescription, symbol: "exclamationmark.triangle")
                    Button("Show Connections File in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([catalog.fileURL])
                    }
                    .awButtonStyle(.link)
                } else {
                    SettingsField(label: String(localized: "Profiles"), isFirst: true) {
                        profilePicker
                    }
                    if let profile = selected {
                        profileDetails(profile)
                    }
                    if let error {
                        status(error, symbol: "exclamationmark.triangle")
                    }
                }
            }

            SettingsSection(index: 2, title: String(localized: "Match a remote")) {
                SettingsField(
                    label: String(localized: "Git remote"),
                    isFirst: true,
                    forwardsAccessibilityToControl: true
                ) {
                    HStack {
                        TextField("", text: $remote)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(previewRoute)
                        Button(String(localized: "Match"), action: previewRoute)
                            .awButtonStyle(.ghost)
                            .disabled(remote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                if let route, route.remote == remote, route.generation == catalog.generation {
                    Text(route.message)
                        .awFont(AwFont.Interface.meta)
                        .foregroundStyle(Color.awesoMux.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .onChange(of: sectionRequest.sourceControlHost, initial: true) { _, _ in
            handleRequestedHost()
        }
        .sheet(item: $editor, onDismiss: handleRequestedHost) { selection in
            SourceControlProfileEditor(selection: selection) { draft in
                try catalog.save(draft, replacing: selection.original)
                self.selection = draft.id
                clearTest()
            }
        }
        .alert(
            String(localized: "Remove connection?"),
            isPresented: Binding(
                get: { pendingRemoval != nil },
                set: { if !$0 { pendingRemoval = nil } }
            ),
            presenting: pendingRemoval
        ) { profile in
            Button(String(localized: "Cancel"), role: .cancel) {}
            Button(String(localized: "Remove"), role: .destructive) {
                do {
                    try catalog.remove(profile)
                    selection = nil
                    clearTest()
                } catch {
                    self.error = error.localizedDescription
                }
            }
        } message: { profile in
            Text(String(localized: "Remove \(profile.name) from Source Control settings?"))
        }
        .task(id: selected) {
            await updateQuota()
        }
        .onReceive(NotificationCenter.default.publisher(for: ForgeBudget.quotaDidChange).receive(on: DispatchQueue.main)) { _ in
            Task { @MainActor in await updateQuota() }
        }
        .task(id: pendingTest) {
            guard let profile = pendingTest else { return }
            await test(profile)
        }
        .onChange(of: catalog.generation) { _, _ in
            if let pendingTest, !catalog.isCurrent(pendingTest) {
                clearTest()
            }
        }
    }

    @ViewBuilder
    private var profilePicker: some View {
        if let selected {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    profileMenu(selected)
                    profileActions(selected)
                }
                .fixedSize(horizontal: true, vertical: false)

                VStack(alignment: .leading, spacing: 8) {
                    profileMenu(selected)
                    profileActions(selected)
                }
            }
        } else {
            addProfileButton
        }
    }

    @ViewBuilder
    private func profileActions(_ selected: SourceControlProfile) -> some View {
        Button(String(localized: "Edit")) { editor = .init(original: selected) }
            .awButtonStyle(.ghost)
        addProfileButton
    }

    private var addProfileButton: some View {
        Button(String(localized: "Add Profile")) {
            editor = .init(original: nil)
        }
        .awButtonStyle(.primary)
    }

    private func profileMenu(_ selected: SourceControlProfile) -> some View {
        Menu {
            ForEach(catalog.profiles) { profile in
                Button {
                    selection = profile.id
                    clearTest()
                } label: {
                    if profile.id == selected.id {
                        Label("\(profile.name) · \(profile.host)", systemImage: "checkmark")
                    } else {
                        Text("\(profile.name) · \(profile.host)")
                    }
                }
            }
        } label: {
            Text(selected.name)
                .awFont(AwFont.Interface.label)
                .foregroundStyle(Color.awesoMux.text)
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: AwRadius.button)
                .fill(Color.awesoMux.surface.elevated)
        )
        .overlay {
            RoundedRectangle(cornerRadius: AwRadius.button)
                .stroke(Color.awesoMux.border, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .accessibilityLabel(String(localized: "Connection profile"))
        .accessibilityValue("\(selected.name), \(selected.host)")
    }
}
