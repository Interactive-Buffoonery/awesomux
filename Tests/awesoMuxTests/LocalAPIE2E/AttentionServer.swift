import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxLocalAPI
import AwesoMuxLocalAPIAccess
import AwesoMuxTestSupport
import Foundation

extension LocalAPIE2E {
    @MainActor static func makeAttentionServer(
        profile: String, access: LocalAPIAccessStore, store: SessionStore, incarnations: [UUID: String],
        beforeReturn: @escaping @MainActor () throws -> Void
    ) throws -> LocalAPIServer {
        let result = try LocalAPIServer(profile: profile, authorization: access.runtimeAuthority.provider) { request, instance, lease in
            store.bindLocalAPIInstance(instance)
            do {
                let agents = store.localAPIAgents(processIncarnations: incarnations).filter {
                    lease.statusScope.allows(workspaceID: $0.workspaceID)
                }
                let page =
                    request.operation == LocalAPIOperation.attentionEvents.rawValue
                    ? try store.localAPIAttentionEvents(
                        cursor: request.cursor, limit: request.limit ?? 0, lease: lease
                    ) : nil
                try beforeReturn()
                return LocalAPIResponse(
                    requestID: request.requestID, profile: profile, appInstanceID: instance, capturedAt: Date(),
                    capabilities: request.operation == LocalAPIOperation.capabilities.rawValue ? LocalAPICapabilities() : nil,
                    agents: request.operation == LocalAPIOperation.listAgents.rawValue ? agents : nil, attentionEvents: page
                )
            } catch {
                return LocalAPIResponse(requestID: request.requestID, error: error as? LocalAPIError ?? .transportFailure)
            }
        }
        store.bindLocalAPIInstance(result.instanceID)
        _ = store.localAPIAgents(processIncarnations: incarnations)
        result.start()
        return result
    }
}
