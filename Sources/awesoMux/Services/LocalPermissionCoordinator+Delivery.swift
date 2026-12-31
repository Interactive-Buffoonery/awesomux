import AwesoMuxCore
import Darwin
import Foundation
import Observation
import UnicodeHygiene

extension LocalPermissionCoordinator {
    func serviceRequests() {
        for request in core.requests {
            let identity = request.identity
            guard let endpoint = endpoints[request.target.paneID], endpoint.target == request.target else { continue }
            guard let state = core.outcome(identity)?.state else { continue }
            let active = state == .pending || state == .recorded || state == .delivering
            let usesFiles = fileRequests.contains(request.invocationID)
            if active { serviceActiveRequest(request, usesFiles: usesFiles, endpoint: endpoint) }
            // Retained outcomes do not service receipts or liveness. Publication
            // has its own bounded retry budget even after a terminal transition.
            if usesFiles, let outcome = core.outcome(identity), outcome.state != .pending && outcome.state != .recorded {
                publishDecision(outcome, endpoint: endpoint)
            }
        }
    }
    private func serviceActiveRequest(_ request: LocalPermissionRequest, usesFiles: Bool, endpoint: LocalPermissionEndpoint) {
        let identity = request.identity
        if usesFiles {
            // A helper may exit immediately after its successful stdout/ACK.
            // Consume that receipt before considering exit or removed req.
            if let ack = LocalPermissionFiles.read(
                LocalPermissionIdentity.self, at: endpoint.file("ack", id: request.invocationID)),
                ack == identity
            {
                core.acknowledge(identity)
            }
            // A receipt closes active servicing immediately.
            if core.outcome(identity)?.state != .delivered {
                let alive = LocalPermissionFiles.helperAlive(request)
                let reqURL = endpoint.file("req", id: request.invocationID)
                if !alive || LocalPermissionFiles.read(LocalPermissionRequest.self, at: reqURL) == nil {
                    core.cancel(identity)
                }
                if core.outcome(identity)?.state == .recorded {
                    _ = core.claimDelivery(identity, now: Date(), helperAlive: alive)
                }
            }
        } else if !LocalPermissionFiles.helperAlive(request) {
            core.cancel(identity)
        }
    }
    func acceptClients() {
        guard listener >= 0 else { return }
        for _ in 0..<16 {
            let socketDescriptor = accept(listener, nil, nil)
            guard socketDescriptor >= 0 else { break }
            var uid: uid_t = 0
            var gid: gid_t = 0
            guard clients.count < 32, getpeereid(socketDescriptor, &uid, &gid) == 0, uid == geteuid(),
                fcntl(socketDescriptor, F_SETFL, O_NONBLOCK) == 0,
                fcntl(socketDescriptor, F_SETFD, FD_CLOEXEC) == 0
            else { close(socketDescriptor); continue }
            var noSignal: Int32 = 1
            _ = setsockopt(socketDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            clients[socketDescriptor] = Client()
        }
    }

    func readClient(_ socketDescriptor: Int32) {
        guard var client = clients[socketDescriptor] else { return }
        if Date().timeIntervalSince(client.connectedAt) > (client.request == nil ? 2 : 125) { disconnect(socketDescriptor); return }
        var bytes = [UInt8](repeating: 0, count: 8192)
        let count = recv(socketDescriptor, &bytes, bytes.count, 0)
        if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) { return }
        guard count > 0 else { disconnect(socketDescriptor); return }
        client.bytes.append(contentsOf: bytes.prefix(count))
        guard client.bytes.count <= LocalPermissionFiles.maximumBytes else { disconnect(socketDescriptor); return }
        if let newline = client.bytes.firstIndex(of: 10) {
            let line = Data(client.bytes[..<newline])
            client.bytes.removeSubrange(...newline)
            if let request = client.request {
                guard client.sent,
                    let ack = try? JSONDecoder().decode(LocalPermissionIdentity.self, from: line), ack == request.identity
                else {
                    disconnect(socketDescriptor); return
                }
                core.acknowledge(ack)
                clients[socketDescriptor] = client
                disconnect(socketDescriptor)
                return
            }
            guard let request = try? JSONDecoder().decode(LocalPermissionRequest.self, from: line), verified(request) else {
                disconnect(socketDescriptor); return
            }
            client.request = request
        }
        clients[socketDescriptor] = client
    }

    func deliver(_ socketDescriptor: Int32) {
        guard var client = clients[socketDescriptor], !client.sent, let request = client.request else { return }
        let identity = request.identity
        if core.outcome(identity)?.state == .recorded {
            _ = core.claimDelivery(identity, now: Date(), helperAlive: LocalPermissionFiles.helperAlive(request))
        }
        guard let outcome = core.outcome(identity), outcome.state != .pending else { return }
        // A second connection or fallback cannot retrieve an answer after the
        // first transport claimed it. Only the claiming fd may write it below.
        if outcome.state == .delivering {
            guard !clients.contains(where: { $0.key != socketDescriptor && $0.value.request?.identity == identity && $0.value.sent }),
                !fileRequests.contains(request.invocationID)
            else { return }
        }
        guard let wire = deliveryOutcome(outcome), var data = try? JSONEncoder().encode(wire) else { return }
        data.append(10)
        let count = data.withUnsafeBytes { Darwin.send(socketDescriptor, $0.baseAddress, $0.count, 0) }
        guard count == data.count else { core.deliveryLost(identity); disconnect(socketDescriptor); return }
        client.sent = true
        clients[socketDescriptor] = client
    }

    func disconnect(_ socketDescriptor: Int32) {
        if let client = clients.removeValue(forKey: socketDescriptor), client.sent, let request = client.request {
            core.deliveryLost(request.identity)
        }
        close(socketDescriptor)
    }

    func watchDirectory(_ endpoint: LocalPermissionEndpoint) {
        let directoryDescriptor = open(endpoint.directory, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
        guard directoryDescriptor >= 0 else { return }
        guard BridgeListenerDirectory.isSecureDirectory(at: endpoint.directory) else { close(directoryDescriptor); return }
        let paneID = endpoint.target.paneID
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: directoryDescriptor, eventMask: [.write, .rename, .delete], queue: .main)
        source.setCancelHandler { close(directoryDescriptor) }
        source.setEventHandler { [weak self, weak source] in
            MainActor.assumeIsolated {
                guard let self, let source, self.endpoints[paneID]?.target == endpoint.target,
                    self.directoryWatches[paneID] === source
                else { return }
                self.dirtyDirectories.insert(paneID)
                if source.data.contains(.delete) || source.data.contains(.rename) {
                    self.directoryWatches.removeValue(forKey: paneID)?.cancel()
                }
            }
        }
        directoryWatches[paneID] = source
        source.resume()
    }

    func scheduleScan(_ endpoint: LocalPermissionEndpoint) {
        let paneID = endpoint.target.paneID
        dirtyDirectories.remove(paneID)
        scanTasks[paneID] = Task { [weak self] in
            let files = await Task.detached(priority: .utility) {
                (try? FileManager.default.contentsOfDirectory(atPath: endpoint.directory)) ?? []
            }.value
            guard !Task.isCancelled, let self, self.endpoints[paneID]?.target == endpoint.target else { return }
            self.scanTasks.removeValue(forKey: paneID)
            let retainedIDs = Set(self.core.requests.map(\.invocationID))
            for name in files.filter({ $0.hasPrefix("dec-") || $0.hasPrefix("ack-") }).prefix(512) {
                let rawID = String(name.dropFirst(4).dropLast(5))
                if let id = UUID(uuidString: rawID), !retainedIDs.contains(id) {
                    unlink(URL(fileURLWithPath: endpoint.directory).appendingPathComponent(name).path)
                }
            }
            for name in files.filter({ $0.hasPrefix("req-") && $0.hasSuffix(".json") }).prefix(128) {
                let url = URL(fileURLWithPath: endpoint.directory).appendingPathComponent(name)
                guard let request = LocalPermissionFiles.read(LocalPermissionRequest.self, at: url),
                    name == "req-\(request.invocationID.uuidString).json", request.target == endpoint.target,
                    self.verified(request)
                else { continue }
                self.fileRequests.insert(request.invocationID)
            }
            self.directoryScanCompleted(endpoint.target)
            self.pump()
        }
    }

    private func publishDecision(_ outcome: LocalPermissionOutcome, endpoint: LocalPermissionEndpoint) {
        let id = outcome.identity.invocationID
        guard publishedDecisions[id] != outcome.state else { return }
        let prior = publicationAttempts[id]
        let attempt = prior?.state == outcome.state ? prior : nil
        guard (attempt?.count ?? 0) < 5, Date().timeIntervalSince(attempt?.last ?? .distantPast) >= 1 else { return }
        let file = endpoint.file("dec", id: id)
        if let existing = LocalPermissionFiles.read(LocalPermissionOutcome.self, at: file), existing.identity == outcome.identity,
            existing.state == outcome.state, existing.choice == (outcome.state == .delivering ? outcome.choice : nil)
        {
            publishedDecisions[id] = outcome.state
            return
        }
        // A terminal transition gets its own bounded publication attempts and
        // replaces an earlier escaped choice with the current choice-free state.
        publicationAttempts[id] = PublicationAttempt(state: outcome.state, count: (attempt?.count ?? 0) + 1, last: Date())
        guard let wire = deliveryOutcome(outcome) else { return }
        if LocalPermissionFiles.write(wire, at: file)
            || (wire.state != .delivering && LocalPermissionFiles.replaceWithTerminalOutcome(wire, at: file))
        {
            publishedDecisions[id] = wire.state
        } else if publicationAttempts[id]?.count == 5 {
            core.deliveryLost(outcome.identity)
        }
    }

    func deliveryOutcome(_ outcome: LocalPermissionOutcome) -> LocalPermissionOutcome? {
        let target = outcome.identity.target
        guard endpoints[target.paneID]?.target == target, outcome.state != .pending, outcome.state != .recorded else {
            core.cancel(outcome.identity)
            return nil
        }
        if outcome.state == .delivering { return outcome }
        // A terminal outcome wakes the hook without delivering a choice.
        var terminal = outcome
        terminal.choice = nil
        return terminal
    }

    static func recordedMessage(_ outcome: LocalPermissionOutcome) -> String {
        return outcome.choice == .allow
            ? String(
                localized: "Allow once recorded on Mac",
                comment: "The Mac recorded a one-time allow; delivery to the hook is not yet confirmed.")
            : String(
                localized: "Deny once recorded on Mac",
                comment: "The Mac recorded a one-time deny; delivery to the hook is not yet confirmed.")
    }

    func announce(_ outcome: LocalPermissionOutcome) {
        guard let context = presentationContexts[outcome.identity.target.paneID]?(outcome.identity.target),
            let invocationNumber = invocationNumbers[outcome.identity.invocationID]
        else { return }
        let message: String
        switch outcome.state {
        case .pending:
            message = String(
                localized: "Claude permission needed", comment: "A local Claude hook is waiting for a one-time permission decision.")
        case .recorded:
            message = Self.recordedMessage(outcome)
        case .delivered:
            message = String(
                localized: "Answer delivered to Claude hook. Tool execution is unconfirmed.",
                comment: "Permission announcement after hook acknowledgement; delivery does not confirm tool execution.")
        case .unknown:
            message = String(
                localized: "Permission delivery unknown",
                comment: "Delivery of the recorded decision is uncertain; do not retry or imply tool execution.")
        case .expired:
            message = String(
                localized: "Permission request expired",
                comment: "The local permission request expired; the hook falls through to the native prompt.")
        case .cancelled:
            message = String(
                localized: "Permission request cancelled",
                comment: "The local permission request was cancelled and cannot receive another decision.")
        case .delivering: return
        }
        if let number = context.panePosition {
            announcement(
                String(
                    localized: "\(context.workspaceName), pane \(number), request \(invocationNumber). \(message)",
                    comment: "Permission announcement: workspace, visible pane number, request number, decision or delivery state."
                ))
        } else if let title = context.tabTitle {
            announcement(
                String(
                    localized: "\(context.workspaceName), tab \(title), request \(invocationNumber). \(message)",
                    comment: "Permission announcement: workspace, hidden tab title, request number, decision or delivery state."
                ))
        }
    }

}
