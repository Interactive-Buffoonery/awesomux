import AwesoMuxBridgeProtocol
import Foundation

extension BridgeHelperCommand {
    static func run(
        envelopes: [BridgeEnvelope],
        on connection: HelperConnection,
        context: Context,
        now: @escaping () -> Date
    ) throws {
        var runtime = HelperPermissionRuntime(token: context.state.token, session: context.session)
        var requestDeadlines: [String: Date] = [:]

        for envelope in envelopes {
            guard case .permissionRequest(let request) = envelope.message else {
                // A fixture cannot turn the helper into an app-side sender.
                if case .permissionDecision = envelope.message { continue }
                try connection.send(envelope)
                continue
            }

            switch runtime.admit(envelope: envelope, now: now()) {
            case .overflow(_, let resolved):
                try connection.send(resolved)
            case .rejected:
                continue
            case .admitted:
                requestDeadlines[envelope.id] = Date(timeIntervalSince1970: request.expiresAt)
                try connection.send(envelope)
            }
        }

        try awaitDecisions(on: connection, context: context, runtime: &runtime, requestDeadlines: requestDeadlines, now: now)
    }

    private static func awaitDecisions(
        on connection: HelperConnection,
        context: Context,
        runtime: inout HelperPermissionRuntime,
        requestDeadlines: [String: Date],
        now: () -> Date
    ) throws {
        while runtime.pendingCount > 0 {
            let liveDeadlines = requestDeadlines.filter { runtime.peek(id: $0.key) != nil }
            guard let wallDeadline = liveDeadlines.values.min() else { break }
            let monotonicDeadline = connection.monotonicNow().addingTimeInterval(
                max(0, wallDeadline.timeIntervalSince(now()))
            )

            do {
                while let decision = try connection.readPermissionDecision(deadline: monotonicDeadline) {
                    guard let outcome = runtime.acceptDecision(decision, now: now()) else { continue }
                    if case .expired = outcome {
                        try connection.send(
                            expiredEnvelope(
                                requestID: decisionID(decision) ?? "", context: context, now: now()
                            ))
                    }
                    break
                }
            } catch HelperConnection.ConnectionError.timedOut {
                for resolved in runtime.sweepExpired(now: wallDeadline) { try connection.send(resolved) }
            } catch {
                _ = runtime.connectionLost()
                throw error
            }
        }
    }

    private static func decisionID(_ envelope: BridgeEnvelope) -> String? {
        guard case .permissionDecision(let decision) = envelope.message else { return nil }
        return decision.inReplyTo
    }

    private static func expiredEnvelope(requestID: String, context: Context, now: Date) -> BridgeEnvelope {
        BridgeEnvelope(
            token: context.state.token, session: context.session, id: UUID().uuidString,
            ts: now.timeIntervalSince1970,
            message: .permissionResolved(PermissionResolved(inReplyTo: requestID, reason: .expired))
        )
    }
}
