import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import Foundation
import SwiftUI
import UnicodeHygiene

@MainActor
final class RemoteBrowserCoordinator {
    private static var presentedRequest: UUID?
    private static var recentRequests: [Date] = []

    private let token: String
    private let session: String
    private weak var settings: AppSettingsStore?
    private let pasteboard: NSPasteboard
    private let destination: () -> String?
    private let window: () -> NSWindow?
    private let isConnected: (BridgeConnectionActor.Generation) async -> Bool
    private let reply: (BridgeEnvelope, BridgeConnectionActor.Generation) async -> Void
    private var pending: Task<Void, Never>?
    private var generation: BridgeConnectionActor.Generation?

    init(
        token: String,
        session: String,
        settings: AppSettingsStore?,
        pasteboard: NSPasteboard = .general,
        destination: @escaping () -> String?,
        window: @escaping () -> NSWindow?,
        isConnected: @escaping (BridgeConnectionActor.Generation) async -> Bool,
        reply: @escaping (BridgeEnvelope, BridgeConnectionActor.Generation) async -> Void
    ) {
        self.token = token
        self.session = session
        self.settings = settings
        self.pasteboard = pasteboard
        self.destination = destination
        self.window = window
        self.isConnected = isConnected
        self.reply = reply
    }

    func receive(_ envelope: BridgeEnvelope, generation: BridgeConnectionActor.Generation) {
        guard case .browserOpenRequest(let request) = envelope.message else { return }
        guard pending == nil else {
            Task { await send(.busy, id: envelope.id, generation: generation) }
            return
        }
        self.generation = generation
        pending = Task { [weak self] in
            guard let self else { return }
            let outcome = await process(request, generation: generation)
            if !Task.isCancelled { await send(outcome, id: envelope.id, generation: generation) }
            if self.generation == generation {
                pending = nil
                self.generation = nil
            }
        }
    }

    func connectionLost(_ generation: BridgeConnectionActor.Generation) {
        guard self.generation == generation else { return }
        teardown()
    }

    func teardown() {
        pending?.cancel()
        pending = nil
        generation = nil
    }

    private func send(_ outcome: BrowserOpenOutcome, id: String, generation: BridgeConnectionActor.Generation) async {
        await reply(
            BridgeEnvelope(
                token: token, session: session, id: UUID().uuidString,
                ts: Date().timeIntervalSince1970,
                message: .browserOpenResult(BrowserOpenResult(inReplyTo: id, outcome: outcome))
            ), generation
        )
    }

    private func process(
        _ request: BrowserOpenRequest, generation: BridgeConnectionActor.Generation
    ) async -> BrowserOpenOutcome {
        guard let settings, settings.workspaces.value.remoteBrowserEnabled else { return .disabled }
        guard let source = destination() else { return .disconnected }
        guard let url = Self.webURL(request.url), let origin = Self.origin(url) else { return .invalid }
        let deadline = min(Date(timeIntervalSince1970: request.expiresAt), Date().addingTimeInterval(120))
        guard deadline > Date() else { return .expired }

        // This cap also covers remembered permissions and survives reconnects.
        Self.recentRequests.removeAll { Date().timeIntervalSince($0) > 10 }
        guard Self.recentRequests.count < 3 else { return .rateLimited }
        Self.recentRequests.append(Date())

        let safeToRemember: Bool
        let warning: String?
        switch URLClassifier.classify(url) {
        case .openDirect:
            safeToRemember = true
            warning = nil
        case .blockConfirm(let reason, let displayHost, let punycodeHost):
            safeToRemember = false
            warning = GhosttyRuntime.alertBodyForBlockedURL(
                url, reason: reason, displayHost: displayHost, punycodeHost: punycodeHost
            )
        }
        let wasRemembered =
            safeToRemember
            && settings.workspaces.value.remoteBrowserAllowedOrigins[source, default: []].contains(origin)
        let permissions = settings.workspaces.value.remoteBrowserAllowedOrigins
        let permissionCapacityAvailable =
            permissions[source].map { $0.count < 128 } ?? (permissions.count < 128)
        var remember = false
        if !wasRemembered {
            guard Self.presentedRequest == nil, let parent = window(), parent.attachedSheet == nil else { return .busy }
            let presentationID = UUID()
            Self.presentedRequest = presentationID
            defer { if Self.presentedRequest == presentationID { Self.presentedRequest = nil } }
            let choice = RemoteBrowserPromptChoice()
            let title = String(localized: "Open this link on your Mac?")
            let panel = AwModal(title: title) { finish in
                VStack(alignment: .leading, spacing: 14) {
                    Text(title).dialogTitle()
                    Text("A program on \(source) wants to open this page in your default browser.")
                        .fixedSize(horizontal: false, vertical: true)
                    RemoteBrowserPromptView(
                        source: source, url: url, warning: warning, choice: choice,
                        canRemember: safeToRemember && !settings.isDiskConfigInvalid && permissionCapacityAvailable,
                        rememberUnavailableReason: safeToRemember && !permissionCapacityAvailable
                            ? String(
                                localized:
                                    "Saved browser permissions are full. Remove a permission in Settings → Workspaces → Managed SSH to save another.",
                                comment: "Remote browser prompt explanation when saved website permissions reach the configured limit"
                            ) : nil
                    )
                    .frame(height: warning == nil ? 230 : 320)
                    HStack(spacing: 10) {
                        Button("Copy Link") { finish(.alertThirdButtonReturn) }.awButtonStyle(.ghost)
                        Spacer()
                        Button("Open Link") { finish(.OK) }.awButtonStyle(.ghost)
                        Button("Cancel") { finish(.cancel) }.keyboardShortcut(.defaultAction).awButtonStyle(.primary)
                    }
                }
                .dialogCard(width: 460)
                .appearanceBridge(settings)
            }
            let expiry = DispatchWorkItem { [weak panel] in
                MainActor.assumeIsolated { panel?.finish(.abort) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline.timeIntervalSinceNow), execute: expiry)
            let response = await panel.run(on: parent)
            expiry.cancel()
            let connected = await isConnected(generation)
            guard !Task.isCancelled, connected, destination() == source else { return .disconnected }
            guard deadline > Date() else { return .expired }
            guard settings.workspaces.value.remoteBrowserEnabled else { return .disabled }
            if response == .alertThirdButtonReturn {
                pasteboard.clearContents()
                return pasteboard.setString(url.absoluteString, forType: .string) ? .copied : .failed
            }
            guard response == .OK else { return .cancelled }
            remember = choice.remember && safeToRemember
        }

        let connected = await isConnected(generation)
        guard !Task.isCancelled, connected, destination() == source else { return .disconnected }
        guard deadline > Date() else { return .expired }
        guard settings.workspaces.value.remoteBrowserEnabled else { return .disabled }
        // A grant revoked while the connection check awaited must not auto-open.
        if wasRemembered && !settings.workspaces.value.remoteBrowserAllowedOrigins[source, default: []].contains(origin) {
            return .cancelled
        }
        guard NSWorkspace.shared.open(url) else { return .failed }
        if remember {
            if !settings.isDiskConfigInvalid {
                settings.workspaces.update { config in
                    if !config.remoteBrowserAllowedOrigins[source, default: []].contains(origin) {
                        config.remoteBrowserAllowedOrigins[source, default: []].append(origin)
                    }
                }
            }
            if !settings.workspaces.value.remoteBrowserAllowedOrigins[source, default: []].contains(origin),
                let parent = window(), parent.attachedSheet == nil
            {
                AppDialog.notice(
                    String(localized: "Link opened, permission not saved"),
                    String(localized: "You will be asked again next time. Check Settings → Advanced → Latest error for details."),
                    in: parent)
            }
        }
        return .opened
    }

    /// Accepts bounded HTTP(S) URLs with a host, valid port, and no unsafe display scalars.
    static func webURL(_ raw: String) -> URL? {
        guard raw.utf8.count <= 4096,
            !raw.unicodeScalars.contains(where: UnicodeHygiene.isUnsafeAlertBodyScalar),
            let url = URL(string: raw),
            let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
            let host = url.host, !host.isEmpty,
            url.port.map({ (1...65535).contains($0) }) ?? true
        else { return nil }
        return url
    }

    static func origin(_ url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host):\(port)"
    }
}
