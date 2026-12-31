import AppKit
import DesignSystem
import SwiftUI

struct SourceControlSettingsPane: View {
    @Environment(SettingsSectionRequest.self) private var sectionRequest
    private let catalog = SourceControlProfiles.shared
    @State private var selection: UUID?
    @State private var editor: SourceControlProfileEditor.Selection?
    @State private var pendingRemoval: SourceControlProfile?
    @State private var pendingTest: SourceControlProfile?
    @State private var testedAccount: ForgeAccount?
    @State private var testedProfile: SourceControlProfile?
    @State private var copiedPromptFor: UUID?
    @State private var remote = ""
    @State private var route: RoutePreview?
    @State private var error: String?
    @State private var quota: (profile: SourceControlProfile, status: ForgeBudget.QuotaStatus)?

    private struct RoutePreview {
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

    private var selected: SourceControlProfile? {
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
                        .awFont(AwFont.UI.meta)
                        .foregroundStyle(Color.aw.text)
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
                .awFont(AwFont.UI.label)
                .foregroundStyle(Color.aw.text)
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: AwRadius.button)
                .fill(Color.aw.surface.elevated)
        )
        .overlay {
            RoundedRectangle(cornerRadius: AwRadius.button)
                .stroke(Color.aw.border, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .accessibilityLabel(String(localized: "Connection profile"))
        .accessibilityValue("\(selected.name), \(selected.host)")
    }
}

extension SourceControlSettingsPane {

    @ViewBuilder
    private func profileDetails(_ profile: SourceControlProfile) -> some View {
        detail(String(localized: "Host"), profile.host)
        detail(
            String(localized: "Provider"),
            profile.host == "github.com" ? String(localized: "GitHub") : String(localized: "GitHub Enterprise")
        )
        detail(
            String(localized: "Expected login"),
            profile.expectedAccount.map { "@\($0.login)" } ?? String(localized: "Unverified")
        )
        refreshField(profile)
        SettingsField(label: String(localized: "Issue and pull request links", comment: "Where to open GitHub links from the terminal")) {
            SourceControlPRDestinationPicker(host: profile.host)
                .id(profile.host)
        }

        rateLimitField(profile)

        SettingsField(label: String(localized: "Advanced")) {
            DisclosureGroup(String(localized: "CLI configuration")) {
                VStack(alignment: .leading, spacing: 6) {
                    detail(String(localized: "Executable"), profile.executable)
                    detail(
                        String(localized: "Config folder"),
                        profile.configDirectory ?? String(localized: "GitHub CLI default")
                    )
                    detail(String(localized: "Proxy"), profile.proxy?.absoluteString ?? String(localized: "None"))
                }
            }
            .awFont(AwFont.UI.label)
        }

        connectionField(profile)

    }

    private func refreshField(_ profile: SourceControlProfile) -> some View {
        SettingsField(
            label: String(localized: "Refresh"),
            hint: String(
                localized: "For manual updates, right-click the branch and choose Refresh Pull Request and Workflow.",
                comment: "How to refresh repository badges manually")
        ) {
            SettingsSegmented(
                options: [
                    .init(value: true, label: String(localized: "Automatic")),
                    .init(value: false, label: String(localized: "Manual only")),
                ],
                selection: Binding(
                    get: { profile.automatic },
                    set: {
                        var changed = profile
                        changed.automatic = $0
                        do {
                            try catalog.save(changed, replacing: profile)
                            if changed != profile { clearTest() }
                        } catch {
                            self.error = error.localizedDescription
                        }
                    }
                )
            )
        }
    }

    private func connectionField(_ profile: SourceControlProfile) -> some View {
        SettingsField(label: String(localized: "Connection")) {
            VStack(alignment: .leading, spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { connectionActions(profile) }
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 8) { connectionActions(profile) }
                }
                if profile.expectedAccount == nil || error != nil {
                    Text(String(localized: "Run setup on this Mac, outside your SSH session."))
                        .awFont(AwFont.UI.label)
                        .foregroundStyle(Color.aw.text2)
                    Button(copiedPromptFor == profile.id ? String(localized: "Copied") : String(localized: "Copy Setup Prompt")) {
                        NSPasteboard.general.clearContents()
                        if NSPasteboard.general.setString(setupPrompt(profile), forType: .string) {
                            copiedPromptFor = profile.id
                        }
                    }
                    .awButtonStyle(.primary, wraps: true)
                    DisclosureGroup(String(localized: "Preview setup prompt")) {
                        Text(setupPrompt(profile))
                            .textSelection(.enabled)
                            .awFont(AwFont.UI.label)
                            .foregroundStyle(Color.aw.text2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(Color.aw.surface.chrome, in: RoundedRectangle(cornerRadius: AwRadius.panel))
                    }
                    .awFont(AwFont.UI.label)
                }
                testStatus(profile)

            }
        }
    }

    @ViewBuilder
    private func testStatus(_ profile: SourceControlProfile) -> some View {
        if pendingTest == profile {
            ProgressView(String(localized: "Testing connection…"))
                .controlSize(.small)
        }
        if testedProfile == profile, let testedAccount {
            let login = "@\(testedAccount.login)"
            let accountMatches = profile.expectedAccount == testedAccount
            status(
                accountMatches
                    ? String(localized: "Verified \(login) on \(profile.host)")
                    : String(localized: "Connected as \(login) on \(profile.host)"),
                symbol: accountMatches ? "checkmark.circle" : "person.crop.circle"
            )
            if !accountMatches {
                Button(String(localized: "Use \(login)")) {
                    do {
                        testedProfile = try catalog.bindAccount(testedAccount, to: profile)
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
                .awButtonStyle(.primary, wraps: true)
            }
        }
    }

    @ViewBuilder
    private func connectionActions(_ profile: SourceControlProfile) -> some View {
        Button(String(localized: "Test Connection")) {
            clearTest()
            pendingTest = profile
        }
        .disabled(pendingTest != nil)
        .awButtonStyle(.primary, wraps: true)
        Button(String(localized: "Remove"), role: .destructive) { pendingRemoval = profile }
            .awButtonStyle(.link)
    }

    private func setupPrompt(_ profile: SourceControlProfile) -> String {
        String(
            localized:
                "Help me connect awesoMux to \(profile.host). Confirm you are running on the Mac that runs awesoMux. If you are in an SSH sandbox, stop and tell me where to run this. Find the native GitHub CLI executable, config folder and proxy used for this account. Check whether gha is a shell alias or wrapper. awesoMux requires a native gh or gha binary and does not evaluate aliases or scripts. Keep other accounts unchanged and never print credentials. Ask before installing software or changing settings. Let me handle sign-in. Verify access with a read-only account check using the same config folder and proxy. Give me the exact Host, Executable, Config folder and Proxy values for Source Control settings. Use absolute paths. awesoMux supports HTTP, HTTPS and SOCKS5 proxies. Do not bypass a required proxy. Walk me through Test Connection and Use."
        )
    }

    private func rateLimitField(_ profile: SourceControlProfile) -> some View {
        SettingsField(label: String(localized: "Rate limit")) {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                let limit = quota?.profile == profile ? quota?.status : nil
                VStack(alignment: .leading, spacing: 4) {
                    if let observation = limit?.observation {
                        Text("\(observation.remaining) of \(observation.limit) remaining")
                            .awFont(AwFont.UI.label)
                            .foregroundStyle(Color.aw.text)
                        if let resource = observation.resource {
                            Text(quotaResourceName(resource))
                                .awFont(AwFont.UI.meta)
                                .foregroundStyle(Color.aw.text2)
                        }
                        if let reset = observation.reset {
                            let time = reset.formatted(.dateTime.month(.abbreviated).day().hour().minute())
                            Text(reset > context.date ? String(localized: "Resets \(time)") : String(localized: "Last reset \(time)"))
                                .awFont(AwFont.UI.meta)
                                .foregroundStyle(Color.aw.text2)
                        }
                    } else {
                        Text(String(localized: "No limit reported yet"))
                            .awFont(AwFont.UI.meta)
                            .foregroundStyle(Color.aw.text2)
                    }
                    if let gate = limit?.gate, gate.until.map({ $0 > context.date }) ?? true {
                        Text(quotaGateDescription(gate))
                            .awFont(AwFont.UI.meta)
                            .foregroundStyle(Color.aw.text)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

extension SourceControlSettingsPane {

    private func updateQuota() async {
        guard let profile = selected, let account = profile.expectedAccount else {
            quota = nil
            return
        }
        let status = await ForgeBudget.shared.quotaStatus(host: profile.host, account: String(account.id))
        guard !Task.isCancelled, selected == profile else { return }
        quota = (profile, status)
    }

    private func quotaResourceName(_ resource: ForgeQuotaResource) -> String {
        switch resource {
        case .core: String(localized: "REST")
        case .graphql: String(localized: "GraphQL")
        case .search: String(localized: "Search")
        case .codeSearch: String(localized: "Code search")
        case .integrationManifest: String(localized: "App manifests")
        case .scim: String(localized: "SCIM")
        case .auditLog: String(localized: "Audit log")
        case .dependencySnapshots: String(localized: "Dependency snapshots")
        case .dependencySBOM: String(localized: "Dependency SBOM")
        case .codeScanning: String(localized: "Code scanning")
        case .other: String(localized: "Other API")
        }
    }

    private func quotaGateDescription(_ gate: ForgeBudget.QuotaStatus.Gate) -> String {
        let when = gate.until?.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        switch gate.reason {
        case .providerThrottle:
            if let when { return String(localized: "Provider paused requests until \(when)") }
            return String(localized: "Provider paused requests")
        case .automaticCeiling, .quotaReserve:
            if let when { return String(localized: "Automatic refresh paused until \(when)") }
            return String(localized: "Automatic refresh paused")
        case .lowQuota:
            return String(localized: "Automatic refresh is slowed")
        case .offline:
            return String(localized: "Offline")
        case .transientFailure:
            if let when { return String(localized: "Retry available \(when)") }
            return String(localized: "Automatic refresh paused after connection failures")
        case .minimumInterval:
            return String(localized: "Waiting to refresh")
        }
    }

    private func detail(_ label: String, _ value: String) -> some View {
        SettingsField(label: label) {
            Text(value)
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(Color.aw.text)
                .textSelection(.enabled)
        }
    }

    private func status(_ message: String, symbol: String) -> some View {
        Label(message, systemImage: symbol)
            .awFont(AwFont.UI.meta)
            .foregroundStyle(Color.aw.text)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func clearTest() {
        pendingTest = nil
        testedProfile = nil
        testedAccount = nil
        error = nil
    }

    private func test(_ profile: SourceControlProfile) async {
        do {
            guard profile.approvedExecutable != nil else {
                throw SourceControlProfileError.invalidExecutable
            }
            let account = try await ForgeClient.shared.test(profile)
            guard !Task.isCancelled, catalog.isCurrent(profile), pendingTest == profile else { return }
            testedProfile = profile
            testedAccount = account
        } catch {
            guard !Task.isCancelled, pendingTest == profile else { return }
            self.error = connectionError(error)
        }
        pendingTest = nil
    }

    private func connectionError(_ error: Error) -> String {
        guard let forgeError = error as? ForgeError else { return error.localizedDescription }
        switch forgeError {
        case .authenticationRequired:
            return String(localized: "Sign in with the GitHub CLI for this connection, then test again.")
        case .accountMismatch:
            return String(localized: "The GitHub CLI account changed. Test the connection again to review the active login.")
        case .profileChanged:
            return SourceControlProfileError.changed.localizedDescription
        case .offline:
            return String(localized: "The provider is unreachable. Check the network and proxy, then test again.")
        case .forbidden:
            return String(localized: "The provider denied access. Check this connection’s GitHub CLI account.")
        case .paused(_, let until):
            if let until {
                return String(localized: "The connection is paused until \(until.formatted()).")
            }
            return String(localized: "The connection is temporarily paused.")
        default:
            return String(localized: "The connection test failed. Check the host and advanced settings.")
        }
    }

    private func previewRoute() {
        let message: String
        do {
            let match = try catalog.resolve(remote: remote)
            message = "\(match.profile.name) · \(match.profile.host) · \(match.slug)"
        } catch {
            message = error.localizedDescription
        }
        route = RoutePreview(generation: catalog.generation, remote: remote, message: message)
    }
}

struct SourceControlProfileEditor: View {
    struct Selection: Identifiable {
        let id = UUID()
        let original: SourceControlProfile?
        var host: String?
    }

    let selection: Selection
    let save: (SourceControlProfile) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: SourceControlProfile
    @State private var proxy: String
    @State private var configDirectory: String
    @State private var error: String?

    init(selection: Selection, save: @escaping (SourceControlProfile) throws -> Void) {
        self.selection = selection
        self.save = save
        let draft = selection.original ?? SourceControlProfile(name: selection.host ?? "", host: selection.host ?? "github.com")
        _draft = State(initialValue: draft)
        _proxy = State(initialValue: draft.proxy?.absoluteString ?? "")
        _configDirectory = State(initialValue: draft.configDirectory ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(selection.original == nil ? String(localized: "Add connection") : String(localized: "Edit connection"))
                .awFont(AwFont.UI.title)
                .accessibilityAddTraits(.isHeader)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    field(String(localized: "Name"), text: $draft.name)
                    field(String(localized: "Host"), text: $draft.host)

                    DisclosureGroup(String(localized: "Advanced")) {
                        VStack(alignment: .leading, spacing: 12) {
                            field(String(localized: "Executable"), text: $draft.executable)
                            field(String(localized: "Config folder"), text: $configDirectory)
                            field(String(localized: "Proxy URL"), text: $proxy)
                            ForEach($draft.mappings) { $mapping in
                                VStack(alignment: .leading, spacing: 8) {
                                    field(String(localized: "Git remote or SSH alias URL"), text: $mapping.remote)
                                    field(String(localized: "Owner/repository"), text: $mapping.repository)
                                    Button(String(localized: "Remove Mapping")) {
                                        let id = mapping.id
                                        draft.mappings.removeAll { $0.id == id }
                                    }
                                    .awButtonStyle(.link, wraps: true)
                                }
                            }
                            Button(String(localized: "Add Repository Mapping")) {
                                draft.mappings.append(.init())
                            }
                            .awButtonStyle(.ghost, wraps: true)
                        }
                        .padding(.top, 8)
                    }
                    .awFont(AwFont.UI.label)
                }
                .padding(1)
            }
            .frame(maxHeight: 330)

            if URL(string: proxy.trimmingCharacters(in: .whitespacesAndNewlines))?.scheme?.lowercased() == "socks5" {
                Label(
                    String(
                        localized:
                            "Older versions of awesoMux can’t load any connections while a SOCKS5 profile is saved. Remove SOCKS5 profiles here before downgrading."
                    ),
                    systemImage: "exclamationmark.triangle"
                )
                .awFont(AwFont.UI.label)
                .fixedSize(horizontal: false, vertical: true)
            }

            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .awFont(AwFont.UI.label)
            }

            HStack {
                Spacer()
                Button(String(localized: "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .awButtonStyle(.ghost)
                Button(String(localized: "Save"), action: saveDraft)
                    .keyboardShortcut(.defaultAction)
                    .awButtonStyle(.primary)
            }
        }
        .dialogSurface(width: 500)
    }

    private func field(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .awFont(AwFont.UI.label)
                .accessibilityHidden(true)
            TextField(title, text: text)
                .labelsHidden()
                .accessibilityLabel(title)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
        }
    }

    private func saveDraft() {
        let proxyText = proxy.trimmingCharacters(in: .whitespacesAndNewlines)
        let config = configDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.proxy = proxyText.isEmpty ? nil : URL(string: proxyText)
        draft.configDirectory = config.isEmpty ? nil : config
        if !proxyText.isEmpty, draft.proxy == nil {
            error = SourceControlProfileError.invalidProxy.localizedDescription
            return
        }
        do {
            try save(draft)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct SourceControlPRDestinationPicker: View {
    @AppStorage private var destination: String

    init(host: String) {
        _destination = AppStorage(wrappedValue: TerminalPRDestination.ask.rawValue, TerminalPRDestination.key(for: host))
    }

    var body: some View {
        SettingsSegmented(
            options: [
                .init(value: TerminalPRDestination.ask, label: String(localized: "Ask")),
                .init(value: TerminalPRDestination.app, label: String(localized: "awesoMux")),
                .init(value: TerminalPRDestination.browser, label: String(localized: "Browser")),
            ],
            selection: Binding(
                get: { TerminalPRDestination(rawValue: destination) ?? .ask },
                set: { destination = $0.rawValue }
            )
        )
    }
}
