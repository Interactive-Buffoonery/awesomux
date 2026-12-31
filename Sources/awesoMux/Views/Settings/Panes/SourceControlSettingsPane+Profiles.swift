import AppKit
import DesignSystem
import SwiftUI

extension SourceControlSettingsPane {

    @ViewBuilder
    func profileDetails(_ profile: SourceControlProfile) -> some View {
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
            .awFont(AwFont.Interface.label)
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
                        .awFont(AwFont.Interface.label)
                        .foregroundStyle(Color.awesoMux.text2)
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
                            .awFont(AwFont.Interface.label)
                            .foregroundStyle(Color.awesoMux.text2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(Color.awesoMux.surface.chrome, in: RoundedRectangle(cornerRadius: AwRadius.panel))
                    }
                    .awFont(AwFont.Interface.label)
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
                            .awFont(AwFont.Interface.label)
                            .foregroundStyle(Color.awesoMux.text)
                        if let resource = observation.resource {
                            Text(resource.quotaDisplayName)
                                .awFont(AwFont.Interface.meta)
                                .foregroundStyle(Color.awesoMux.text2)
                        }
                        if let reset = observation.reset {
                            let time = reset.formatted(.dateTime.month(.abbreviated).day().hour().minute())
                            Text(reset > context.date ? String(localized: "Resets \(time)") : String(localized: "Last reset \(time)"))
                                .awFont(AwFont.Interface.meta)
                                .foregroundStyle(Color.awesoMux.text2)
                        }
                    } else {
                        Text(String(localized: "No limit reported yet"))
                            .awFont(AwFont.Interface.meta)
                            .foregroundStyle(Color.awesoMux.text2)
                    }
                    if let gate = limit?.gate, gate.until.map({ $0 > context.date }) ?? true {
                        Text(quotaGateDescription(gate))
                            .awFont(AwFont.Interface.meta)
                            .foregroundStyle(Color.awesoMux.text)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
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
                .awFont(AwFont.Interface.title)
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
                    .awFont(AwFont.Interface.label)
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
                .awFont(AwFont.Interface.label)
                .fixedSize(horizontal: false, vertical: true)
            }

            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .awFont(AwFont.Interface.label)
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
                .awFont(AwFont.Interface.label)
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

private extension ForgeQuotaResource {
    var quotaDisplayName: String {
        switch self {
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
}
