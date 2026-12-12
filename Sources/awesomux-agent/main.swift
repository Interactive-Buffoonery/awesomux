import AwesoMuxConfig
import AwesoMuxLocalAPI
import AwesoMuxLocalAPIAccess
import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())

if arguments == ["--help"] {
    print(
        """
        Usage: awesomux-agent --profile <profile> --agent <name> <operation> [options]

        Use the absolute helper path from Copy Setup Command in Settings → Agents.
        Replace the final list with one of these operations:

          get_capabilities
          read --pane "$AWESOMUX_PANE_ID"
          focus --name 'Worker'
          split --pane "$AWESOMUX_PANE_ID" --direction right --name 'Worker'
          split --name 'Worker' --direction down --new-name 'Reviewer'

        Inside a local pane, use --profile "$AWESOMUX_PROFILE" for its profile.
        Outside a pane, use list to find the pane ID.
        """)
    exit(0)
}

func emitLine(_ value: some Encodable) throws {
    var data = try LocalAPIContract.encoder().encode(value)
    data.append(10)
    try FileHandle.standardOutput.write(contentsOf: data)
}

func failure(_ error: LocalAPIError, requestID: UUID? = nil) -> LocalAPIResponse {
    let message: String? =
        switch error {
        case .appUnavailable:
            "Open awesoMux for the requested profile. In Settings → Agents, enable Allow outside apps and use Copy Setup Command."
        case .socketAccessDenied:
            "macOS denied this process access to the awesoMux socket. Ask the user or administrator whether this environment allows local app connections."
        case .credentialUnavailable:
            "Check the profile and registered agent name against Copy Setup Command in Settings → Agents."
        default:
            nil
        }
    return LocalAPIResponse(requestID: requestID, error: error, message: message)
}

let response: LocalAPIResponse
if arguments.count >= 5, arguments[0] == "--profile",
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
        var targetName: String?
        var name: String?
        var direction: String?
        var text: String?
        var key: String?
        if operation.isLayout || operation.isPaneIO || operation == .watch {
            guard !arguments.count.isMultiple(of: 2) else { throw LocalAPIError.invalidRequest }
            var options: [String: String] = [:]
            for index in stride(from: 5, to: arguments.count, by: 2) {
                guard options.updateValue(arguments[index + 1], forKey: arguments[index]) == nil else {
                    throw LocalAPIError.invalidRequest
                }
            }
            if let value = options.removeValue(forKey: "--pane") {
                guard let id = UUID(uuidString: value) else { throw LocalAPIError.invalidRequest }
                paneID = id
            }
            if let value = options.removeValue(forKey: "--target-version") {
                guard let version = UUID(uuidString: value) else { throw LocalAPIError.invalidRequest }
                targetVersion = version
            }
            direction = options.removeValue(forKey: "--direction")
            text = options.removeValue(forKey: "--text")
            key = options.removeValue(forKey: "--key")
            let suppliedName = options.removeValue(forKey: "--name")
            if operation == .create || (operation == .split && paneID != nil) {
                name = suppliedName
            } else {
                targetName = suppliedName
                if operation == .split { name = options.removeValue(forKey: "--new-name") }
            }
            guard options.isEmpty else { throw LocalAPIError.invalidRequest }
        } else if operation == .agentContext {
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
            paneID: paneID, targetVersion: targetVersion, limit: limit, source: source, cursor: cursor,
            targetName: targetName, name: name, direction: direction, text: text, key: key
        )
        if operation.isLayout || operation.isPaneIO || operation == .watch { try request.validatePaneArguments(for: operation) }
        do {
            if operation == .watch {
                let result = try LocalAPIClient.watch(request, accepted: { try emitLine($0) }, receive: { try emitLine($0) })
                if result.error == nil { exit(0) }
                response = result
            } else {
                response = try LocalAPIClient.call(request)
            }
        } catch {
            let apiError = (error as? LocalAPIError) ?? .transportFailure
            response = failure(apiError == .cancelled ? .transportFailure : apiError, requestID: request.requestID)
        }
    } catch {
        response = failure(error as? LocalAPIError ?? .credentialUnavailable)
    }
} else {
    response = LocalAPIResponse(error: .invalidRequest)
}
try emitLine(response)
exit(response.error == nil ? 0 : 1)
