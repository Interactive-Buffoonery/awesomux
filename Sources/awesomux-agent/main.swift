import AwesoMuxConfig
import AwesoMuxLocalAPI
import AwesoMuxLocalAPIAccess
import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())

let response: LocalAPIResponse
if [5, 7, 9, 13].contains(arguments.count), arguments[0] == "--profile",
    let profile = AppRuntimeProfile(localAPIProfile: arguments[1]),
    arguments[2] == "--agent",
    let operation = LocalAPIOperation(rawValue: arguments[4])
{
    do {
        var paneID: UUID?
        var targetVersion: UUID?
        var limit: Int?
        var source: LocalAPIContextSource?
        var cursor: String?
        if operation == .agentContext {
            guard arguments.count == 13, arguments[5] == "--pane-id",
                let parsedPaneID = UUID(uuidString: arguments[6]),
                arguments[7] == "--target-version", let parsedVersion = UUID(uuidString: arguments[8]),
                arguments[9] == "--limit", let parsedLimit = Int(arguments[10]), parsedLimit > 0,
                arguments[11] == "--source", let parsedSource = LocalAPIContextSource(rawValue: arguments[12])
            else { throw LocalAPIError.invalidRequest }
            paneID = parsedPaneID
            targetVersion = parsedVersion
            limit = parsedLimit
            source = parsedSource
        } else if operation == .attentionEvents {
            guard [7, 9].contains(arguments.count), arguments[5] == "--limit",
                let parsedLimit = Int(arguments[6]), parsedLimit > 0
            else { throw LocalAPIError.invalidRequest }
            limit = parsedLimit
            if arguments.count == 9 {
                guard arguments[7] == "--cursor", !arguments[8].isEmpty, arguments[8].utf8.count <= 2048
                else { throw LocalAPIError.invalidRequest }
                cursor = arguments[8]
            }
        } else if arguments.count != 5 {
            throw LocalAPIError.invalidRequest
        }
        let token = try LocalAPIAgentToken.load(name: arguments[3], supportDirectory: profile.supportDirectoryURL)
        let request = LocalAPIRequest(
            profile: arguments[1],
            operation: operation,
            connectionID: token.connectionID,
            credential: token.credential,
            paneID: paneID, targetVersion: targetVersion, limit: limit, source: source, cursor: cursor
        )
        do {
            response = try LocalAPIClient.call(request)
        } catch {
            let apiError = error as? LocalAPIError
            response = LocalAPIResponse(
                requestID: request.requestID,
                error: apiError == .cancelled ? .transportFailure : (apiError ?? .transportFailure)
            )
        }
    } catch {
        response = LocalAPIResponse(error: error as? LocalAPIError ?? .credentialUnavailable)
    }
} else {
    response = LocalAPIResponse(error: .invalidRequest)
}
let data = try LocalAPIContract.encoder().encode(response)
FileHandle.standardOutput.write(data)
FileHandle.standardOutput.write(Data([10]))
exit(response.error == nil ? 0 : 1)
