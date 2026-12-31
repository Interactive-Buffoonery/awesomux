import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxConfig
import AwesoMuxLocalAPI
import AwesoMuxLocalAPIAccess
import Darwin
import Foundation
import os

enum LocalAPIProcessSource: Sendable, Equatable {
    case daemon(AmxDaemonIncarnation)
    case foreground(pid_t)

    nonisolated func agentIncarnation(provider: AgentKind) -> String? {
        var pid: pid_t
        switch self {
        case .daemon(let daemon):
            guard ProcessLivenessProbe.matchesDaemonIncarnation(daemon),
                let daemonPID = pid_t(exactly: daemon.pid),
                let foreground = ProcessLivenessProbe.terminalForegroundPID(daemonPID: daemonPID)
            else { return nil }
            pid = foreground
        case .foreground(let foreground):
            pid = foreground
        }
        var terminalDevice: UInt32?
        // A tool may own the foreground group; walk to the provider ancestor
        // on the same terminal, including provider-launched tool shells.
        for _ in 0..<16 {
            guard let comm = ProcessLivenessProbe.foregroundComm(pid: pid),
                let startedAt = ProcessLivenessProbe.processStartTime(pid: pid)
            else { return nil }
            var info = proc_bsdinfo()
            let size = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
            guard size == Int32(MemoryLayout<proc_bsdinfo>.size) else { return nil }
            if let terminalDevice, terminalDevice != info.e_tdev { return nil }
            terminalDevice = info.e_tdev
            if AgentPromptGate.foregroundCommandMatches(provider, observedCommand: comm) {
                guard ProcessLivenessProbe.processStartTime(pid: pid) == startedAt else { return nil }
                return "local:\(pid):\(startedAt)"
            }
            guard info.pbi_ppid > 1,
                let parent = pid_t(exactly: info.pbi_ppid), parent != pid
            else { return nil }
            pid = parent
        }
        return nil
    }
}

@MainActor
final class LocalAPIService {
    private var server: LocalAPIServer?
    let instanceID = UUID()
    private let capture: LocalAPIServer.Capture
    private let prepareWatch: LocalAPIServer.PrepareWatch
    private let profileValue: String
    private static let logger = Logger(subsystem: "com.interactivebuffoonery.awesomux", category: "LocalAPI")

    init(
        store: SessionStore,
        runtime: GhosttyRuntime,
        accessStore: LocalAPIAccessStore,
        raiseWindow: @escaping @MainActor () -> Void,
        evictFloatingSlot: @escaping @MainActor (UUID) -> Void,
        profile: AppRuntimeProfile = .current
    ) throws {
        let profileValue = profile.environmentValue
        guard accessStore.ownsAuthority, accessStore.loadFailure == nil else { throw LocalAPIError.accessDisabled }
        let authority = accessStore.runtimeAuthority
        let capture: LocalAPIServer.Capture = { [weak store, weak runtime] request, instance, lease in
            guard let store, let runtime else { return LocalAPIResponse(requestID: request.requestID, error: .appUnavailable) }
            let operation = LocalAPIOperation(rawValue: request.operation)
            if operation?.isLayout == true {
                return Self.layoutResponse(
                    request, instance: instance, lease: lease,
                    target: (store, runtime), actions: (raiseWindow, evictFloatingSlot))
            }
            store.bindLocalAPIInstance(instance)
            if let operation, operation.isPaneIO {
                return await Self.paneIOResponse(
                    request, operation: operation, instance: instance, lease: lease,
                    authorization: authority.provider, store: store, runtime: runtime
                )
            }
            if operation == .agentContext {
                return await Self.contextResponse(
                    request, instance: instance, lease: lease, authorization: authority.provider, target: (store, runtime))
            }
            return await Self.statusResponse(
                request, instance: instance, lease: lease, profileValue: profileValue, target: (store, runtime))
        }
        self.profileValue = profileValue
        self.capture = capture
        self.prepareWatch = { [weak store, weak runtime] request, lease, deadline in
            guard let store, let runtime else { throw LocalAPIError.appUnavailable }
            return try await Self.prepareWatch(
                request, lease: lease, authorization: authority.provider, store: store, runtime: runtime, deadline: deadline
            )
        }
        store.bindLocalAPIInstance(instanceID)
        try setOutsideAppAccess(accessStore.state.globallyEnabled, accessStore: accessStore)
        accessStore.setGlobalAccessHandler { [weak self, weak accessStore] enabled in
            guard let self, let accessStore else { return }
            try self.setOutsideAppAccess(enabled, accessStore: accessStore)
        }
    }

    private func setOutsideAppAccess(_ enabled: Bool, accessStore: LocalAPIAccessStore) throws {
        if enabled {
            let server = try LocalAPIServer(
                profile: profileValue, instanceID: instanceID,
                authorization: accessStore.runtimeAuthority.provider, prepareWatch: prepareWatch, capture: capture
            )
            self.server = server
            accessStore.setInvalidationHandler { [weak server] connectionID in
                server?.invalidate(connectionID: connectionID)
            }
            server.start()
        } else {
            server?.stop()
            server = nil
        }
    }

    func stop() {
        server?.stop()
        server = nil
    }

    static func start(
        store: SessionStore,
        runtime: GhosttyRuntime,
        accessStore: LocalAPIAccessStore,
        raiseWindow: @escaping @MainActor () -> Void,
        evictFloatingSlot: @escaping @MainActor (UUID) -> Void
    ) -> LocalAPIService? {
        // Bare SwiftPM test processes have no supported public runtime profile.
        guard case .test = AppRuntimeProfile.current else {
            do {
                return try LocalAPIService(
                    store: store, runtime: runtime, accessStore: accessStore,
                    raiseWindow: raiseWindow, evictFloatingSlot: evictFloatingSlot
                )
            } catch {
                accessStore.relinquishAuthority()
                logger.error("Local API unavailable: \(String(describing: error), privacy: .public)")
                return nil
            }
        }
        return nil
    }

    static func sampleContextTarget(
        paneID: UUID, store: SessionStore, runtime: GhosttyRuntime
    ) async throws -> LocalAPIAgent {
        let providers = try store.localAPIProviders()
        guard let provider = providers[paneID] else { throw LocalAPIError.staleTarget }
        let key = store.localAPIRoutingKeys()[paneID]
        let source = runtime.localAPIProcessSources()[paneID]
        let worker = Task.detached(priority: .utility) { source?.agentIncarnation(provider: provider) }
        let incarnation = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        try Task.checkCancellation()
        guard (try store.localAPIProviders())[paneID] == provider,
            store.localAPIRoutingKeys()[paneID] == key,
            runtime.localAPIProcessSources()[paneID] == source
        else { throw LocalAPIError.staleTarget }
        let incarnations = incarnation.map { [paneID: $0] } ?? [:]
        guard let agent = store.localAPIAgents(processIncarnations: incarnations, limitedTo: [paneID]).first else {
            throw LocalAPIError.staleTarget
        }
        return agent
    }

}

extension LocalAPIService {
    private static func layoutResponse(
        _ request: LocalAPIRequest, instance: UUID, lease: LocalAPIAuthorizationLease,
        target: (SessionStore, GhosttyRuntime), actions: (@MainActor () -> Void, @MainActor (UUID) -> Void)
    ) -> LocalAPIResponse {
        let (store, runtime) = target
        let (raiseWindow, evictFloatingSlot) = actions
        let response = store.localAPILayoutResponse(
            request, instance: instance, lease: lease,
            didSplit: { runtime.noteInteractiveSplit($0, from: $1) },
            didClose: { paneID, closedWorkspace in
                if let closedWorkspace {
                    evictFloatingSlot(closedWorkspace.id)
                    runtime.discardSurfaces(for: closedWorkspace)
                } else {
                    runtime.discardSurface(for: paneID)
                }
            }
        )
        if LocalAPIOperation(rawValue: request.operation) == .focus, response.error == nil, let pane = response.pane {
            raiseWindow()
            PrimaryContentFocusRouter.requestTerminalFocus(
                sessionID: pane.workspaceID, paneID: pane.paneID, sessionStore: store
            )
        }
        return response

    }

    private static func contextResponse(
        _ request: LocalAPIRequest, instance: UUID, lease: LocalAPIAuthorizationLease,
        authorization: LocalAPIAuthorizationProvider, target: (SessionStore, GhosttyRuntime)
    ) async -> LocalAPIResponse {
        let (store, runtime) = target
        return await LocalAPIContextCapture.response(
            request: request, instanceID: instance, lease: lease,
            authorization: authorization,
            sample: {
                guard let paneID = request.paneID else { throw LocalAPIError.invalidRequest }
                guard let workspaceID = store.sessionIDContainingPane(paneID) else { throw LocalAPIError.staleTarget }
                guard lease.statusScope.allows(workspaceID: workspaceID) else { throw LocalAPIError.permissionDenied }
                return try await Self.sampleContextTarget(paneID: paneID, store: store, runtime: runtime)
            },
            read: { agent, source, limit in
                guard let workspace = store.session(id: agent.workspaceID),
                    let pane = workspace.layout.pane(id: agent.paneID)
                else { throw LocalAPIError.staleTarget }
                guard case .local = pane.executionPlan else { throw LocalAPIError.remoteContext }
                if source == .terminalHistory {
                    return (try await runtime.localAPIHistory(paneID: agent.paneID, limit: limit), false)
                }
                guard let kind = AgentKind(rawValue: agent.provider),
                    let home = AgentTranscriptPaneInputs.resolutionAttempts(
                        for: kind, integrations: runtime.agentIntegrations
                    ).first?.configHome
                else { throw LocalAPIError.unsupportedProvider }
                let plan = pane.executionPlan
                let chrome = AgentTranscriptOpener.localizedChrome(agentKind: kind)
                let worker = Task.detached(priority: .utility) {
                    try Task.checkCancellation()
                    return try LocalAPIContextReader.read(
                        agentKind: kind, executionPlan: plan, configHome: home,
                        sessionID: agent.providerSessionID, limit: limit, chrome: chrome
                    )
                }
                let rendered = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                return (rendered.text, rendered.isTruncated)
            }
        )
    }

    private static func statusResponse(
        _ request: LocalAPIRequest, instance: UUID, lease: LocalAPIAuthorizationLease,
        profileValue: String, target: (SessionStore, GhosttyRuntime)
    ) async -> LocalAPIResponse {
        let (store, runtime) = target
        let operation = LocalAPIOperation(rawValue: request.operation)
        var agents: [LocalAPIAgent]?
        if operation == .listAgents {
            do {
                agents = try await listAgents(store: store, runtime: runtime, lease: lease)
            } catch {
                return LocalAPIResponse(requestID: request.requestID, error: error as? LocalAPIError ?? .transportFailure)
            }
        }
        var attentionEvents: LocalAPIAttentionPage?
        if operation == .attentionEvents {
            do {
                attentionEvents = try store.localAPIAttentionEvents(
                    cursor: request.cursor, limit: request.limit ?? 0, lease: lease,
                    includeCommandEvents: request.includeCommandEvents ?? false
                )
            } catch {
                return LocalAPIResponse(requestID: request.requestID, error: error as? LocalAPIError ?? .transportFailure)
            }
        }
        return LocalAPIResponse(
            requestID: request.requestID, profile: profileValue, appInstanceID: instance,
            capturedAt: Date(), connectionStatus: operation == .connectionStatus ? .connected : nil,
            capabilities: operation == .capabilities ? LocalAPICapabilities(lease: lease) : nil,
            agents: operation == .listAgents ? agents : nil,
            attentionEvents: attentionEvents
        )
    }

    private static func listAgents(
        store: SessionStore, runtime: GhosttyRuntime, lease: LocalAPIAuthorizationLease
    ) async throws -> [LocalAPIAgent] {
        let providers: [UUID: AgentKind]
        do {
            providers = try store.localAPIProviders()
        } catch {
            throw LocalAPIError.staleTarget
        }
        let workspaceIDs = store.localAPIWorkspaceIDs()
        let candidatePaneIDs = Set(
            workspaceIDs.compactMap { paneID, workspaceID in
                lease.statusScope.allows(workspaceID: workspaceID) ? paneID : nil
            })
        let keys = store.localAPIRoutingKeys().filter { candidatePaneIDs.contains($0.key) }
        let sources = runtime.localAPIProcessSources().filter { candidatePaneIDs.contains($0.key) }
        let probeTask = Task.detached(priority: .utility) {
            return sources.reduce(into: [UUID: String]()) { result, item in
                guard !Task.isCancelled, let provider = providers[item.key], provider != .shell,
                    let incarnation = item.value.agentIncarnation(provider: provider)
                else { return }
                result[item.key] = incarnation
            }
        }
        let incarnations = await withTaskCancellationHandler {
            await probeTask.value
        } onCancel: {
            probeTask.cancel()
        }
        guard !Task.isCancelled else { throw LocalAPIError.cancelled }
        guard let currentProviders = try? store.localAPIProviders(), providers == currentProviders,
            keys == store.localAPIRoutingKeys().filter({ candidatePaneIDs.contains($0.key) }),
            sources == runtime.localAPIProcessSources().filter({ candidatePaneIDs.contains($0.key) })
        else { throw LocalAPIError.staleTarget }
        return store.localAPIAgents(processIncarnations: incarnations, limitedTo: candidatePaneIDs).filter {
            lease.statusScope.allows(workspaceID: $0.workspaceID)
        }
    }
}
