import Foundation

struct LocalAPIRequestDecoder {
    let profile: String

    func decode(_ data: Data, requestID: inout UUID?) throws -> (LocalAPIRequest, LocalAPIOperation) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            Set(object.keys).isSubset(of: [
                "schemaVersion", "requestID", "profile", "operation", "connectionID", "credential", "paneID", "targetVersion", "limit",
                "source", "cursor", "includeCommandEvents", "targetName", "name", "direction", "text", "key",
            ]),
            let request = try? LocalAPIContract.decoder().decode(LocalAPIRequest.self, from: data)
        else { throw LocalAPIError.invalidRequest }
        requestID = request.requestID
        let operation = try validateOperation(request, object: object)
        try validateArguments(request, operation: operation)
        return (request, operation)
    }

    private func validateOperation(_ request: LocalAPIRequest, object: [String: Any]) throws -> LocalAPIOperation {
        guard request.schemaVersion == LocalAPIContract.version else { throw LocalAPIError.unsupportedVersion }
        guard request.profile == profile else { throw LocalAPIError.profileMismatch }
        guard let operation = LocalAPIOperation(rawValue: request.operation) else { throw LocalAPIError.unsupportedOperation }
        guard operation == .attentionEvents || object["includeCommandEvents"] == nil else {
            throw LocalAPIError.invalidRequest
        }
        if !operation.isPaneIO {
            guard object["text"] == nil, object["key"] == nil else { throw LocalAPIError.invalidRequest }
        }
        if !operation.isLayout && !operation.isPaneIO && operation != .watch {
            guard object["targetName"] == nil, object["name"] == nil, object["direction"] == nil else {
                throw LocalAPIError.invalidRequest
            }
        }
        return operation
    }

    private func validateArguments(_ request: LocalAPIRequest, operation: LocalAPIOperation) throws {
        switch operation {
        case .agentContext:
            guard request.paneID != nil, request.targetVersion != nil,
                request.source != nil, request.cursor == nil, let limit = request.limit, limit > 0
            else { throw LocalAPIError.invalidRequest }
        case .attentionEvents:
            guard request.paneID == nil, request.targetVersion == nil, request.source == nil,
                let limit = request.limit, limit > 0,
                request.cursor.map({ !$0.isEmpty && $0.utf8.count <= 2048 }) ?? true
            else { throw LocalAPIError.invalidRequest }
        case .connectionStatus, .capabilities, .listAgents:
            guard request.paneID == nil, request.targetVersion == nil,
                request.source == nil, request.limit == nil, request.cursor == nil
            else { throw LocalAPIError.invalidRequest }
        case .list, .create, .split, .focus, .close, .read, .watch, .paste, .key:
            try request.validatePaneArguments(for: operation)
        }
    }
}
