import AwesoMuxBridgeProtocol
import Foundation

public enum BridgeHelperCommand {
    /// Protocols this helper build understands. `--version` prints each on
    /// its own line. A list, not a single string, so a
    /// future protocol bump can advertise both the old and new version
    /// during rollout.
    public static let supportedProtocols = [
        "awesomux-bridge-v1", "awesomux-browser-v1", "awesomux-handoff-v1", "awesomux-liveness-v1",
    ]
    private static let supportedBridgeProtocols = ["awesomux-bridge-v1"]
    private static let browserProtocol = "awesomux-browser-v1"

    /// `--self-check` exit codes, ordered by the stage that failed:
    /// `unavailable` fails custody; the later codes mean custody passed
    /// but the round-trip did not.
    public enum SelfCheckExit {
        public static let unavailable: Int32 = 1
        public static let incompatibleProtocol: Int32 = 2
        public static let handshakeFailed: Int32 = 3
    }

    public static func run(
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: @escaping () -> Date = Date.init,
        readState: (String) -> BridgeStateFile? = { BridgeStateFileCustody.read(path: $0) },
        connect: (BridgeStateFile, String) throws -> HelperConnection = { state, session in
            try HelperConnection.connect(state: state, session: session)
        },
        receiveHandoff: (String, String, Int) throws -> HandoffReceiver.Receipt = {
            try HandoffReceiver.receive(session: $0, advisoryName: $1, expectedBytes: $2)
        },
        probeLiveness: (String) throws -> RemoteForegroundLivenessReport = defaultLivenessProbe,
        output: (String) -> Void = writeStandardOutput,
        errorOutput: (String) -> Void = writeStandardError
    ) -> Int32 {
        if arguments == ["--version"] {
            supportedProtocols.forEach(output)
            return 0
        }

        func contextProvider() -> Context? {
            loadContext(environment: environment, readState: readState)
        }

        if arguments == ["--self-check"] {
            return selfCheck(contextProvider: contextProvider, connect: connect, now: now, errorOutput: errorOutput)
        }

        if arguments.first == "receive-handoff" {
            return receiveFile(arguments: arguments, receiveHandoff: receiveHandoff, output: output, errorOutput: errorOutput)
        }

        if arguments.first == "foreground-liveness" {
            return reportLiveness(arguments: arguments, probeLiveness: probeLiveness, output: output, errorOutput: errorOutput)
        }

        if arguments.first == "browser-open" {
            return openBrowser(arguments: arguments, contextProvider: contextProvider, connect: connect, now: now, errorOutput: errorOutput)
        }

        if arguments.count == 2, arguments[0] == "--emit" {
            return emitFixture(arguments: arguments, contextProvider: contextProvider, connect: connect, now: now)
        }

        return 0
    }
}

extension BridgeHelperCommand {
    private static func selfCheck(
        contextProvider: () -> Context?,
        connect: (BridgeStateFile, String) throws -> HelperConnection,
        now: @escaping () -> Date,
        errorOutput: (String) -> Void
    ) -> Int32 {
        // Exit codes distinguish custody from round-trip failure even
        // when the exec channel discards stderr.
        guard let context = contextProvider() else {
            errorOutput("awesoMuxBridgeHelper: bridge unavailable")
            return SelfCheckExit.unavailable
        }
        guard supportedBridgeProtocols.contains(context.state.proto) else {
            errorOutput("awesoMuxBridgeHelper: incompatible protocol")
            return SelfCheckExit.incompatibleProtocol
        }
        do {
            let connection = try connect(context.state, context.session)
            try connection.handshake(proto: context.state.proto, helper: helperVersion, wallNow: now())
            return 0
        } catch {
            errorOutput("awesoMuxBridgeHelper: handshake failed")
            return SelfCheckExit.handshakeFailed
        }
    }

    private static func receiveFile(
        arguments: [String],
        receiveHandoff: (String, String, Int) throws -> HandoffReceiver.Receipt,
        output: (String) -> Void,
        errorOutput: (String) -> Void
    ) -> Int32 {
        guard let handoff = parseHandoffArguments(arguments) else {
            errorOutput("awesoMuxBridgeHelper: invalid handoff arguments")
            return 64
        }
        do {
            let receipt = try receiveHandoff(handoff.session, handoff.name, handoff.expectedBytes)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            guard let data = try? encoder.encode(receipt),
                let line = String(data: data, encoding: .utf8)
            else {
                errorOutput("awesoMuxBridgeHelper: handoff failed")
                return 1
            }
            output(line)
            return 0
        } catch {
            errorOutput("awesoMuxBridgeHelper: handoff failed")
            return 1
        }
    }

    private static func reportLiveness(
        arguments: [String],
        probeLiveness: (String) throws -> RemoteForegroundLivenessReport,
        output: (String) -> Void,
        errorOutput: (String) -> Void
    ) -> Int32 {
        guard arguments.count == 3,
            arguments[1] == "--session",
            TerminalSessionID.isValid(arguments[2])
        else {
            errorOutput("awesoMuxBridgeHelper: invalid liveness arguments")
            return 64
        }
        guard let report = try? probeLiveness(arguments[2]),
            let data = try? report.encoded(),
            let line = String(data: data, encoding: .utf8)
        else {
            errorOutput("awesoMuxBridgeHelper: liveness probe failed")
            return 1
        }
        output(line)
        return 0
    }

    private static func openBrowser(
        arguments: [String],
        contextProvider: () -> Context?,
        connect: (BridgeStateFile, String) throws -> HelperConnection,
        now: @escaping () -> Date,
        errorOutput: (String) -> Void
    ) -> Int32 {
        let suppliedURL = arguments.dropFirst().first ?? ""
        guard let request = parseBrowserArguments(arguments) else {
            errorOutput("awesoMuxBridgeHelper: invalid browser request")
            if !suppliedURL.isEmpty { errorOutput(copyableBrowserURL(suppliedURL)) }
            return 64
        }
        guard let context = contextProvider() else {
            return browserFailure("bridge unavailable", url: request.url, output: errorOutput)
        }
        do {
            let connection = try connect(context.state, context.session)
            let macTime = try connection.handshake(proto: browserProtocol, helper: helperVersion, wallNow: now())
            let requestID = UUID().uuidString
            // Expiry is evaluated by the Mac, whose clock can differ from this host's.
            let expiresAt = macTime.addingTimeInterval(request.timeout).timeIntervalSince1970
            try connection.send(
                BridgeEnvelope(
                    token: context.state.token,
                    session: context.session,
                    id: requestID,
                    ts: now().timeIntervalSince1970,
                    message: .browserOpenRequest(
                        BrowserOpenRequest(url: request.url, expiresAt: expiresAt)
                    )
                )
            )
            let deadline = connection.monotonicNow().addingTimeInterval(request.timeout)
            let envelope = try connection.readBrowserResult(requestID: requestID, deadline: deadline)
            guard case .browserOpenResult(let result) = envelope.message else {
                return browserFailure("invalid response", url: request.url, output: errorOutput)
            }
            guard result.outcome == .opened else {
                return browserFailure(result.outcome.rawValue, url: request.url, output: errorOutput)
            }
            return 0
        } catch HelperConnection.ConnectionError.busy {
            return browserFailure("busy", url: request.url, output: errorOutput)
        } catch HelperConnection.ConnectionError.timedOut {
            return browserFailure("expired", url: request.url, output: errorOutput)
        } catch {
            return browserFailure("disconnected", url: request.url, output: errorOutput)
        }
    }

    private static func emitFixture(
        arguments: [String],
        contextProvider: () -> Context?,
        connect: (BridgeStateFile, String) throws -> HelperConnection,
        now: @escaping () -> Date
    ) -> Int32 {
        guard let context = contextProvider(),
            supportedBridgeProtocols.contains(context.state.proto),
            let contents = try? BoundedUTF8FileReader.read(path: arguments[1])
        else {
            return 0
        }
        do {
            let connection = try connect(context.state, context.session)
            try connection.handshake(proto: context.state.proto, helper: helperVersion, wallNow: now())
            let envelopes = contents.split(whereSeparator: \.isNewline).compactMap {
                BridgeFixtureEvent.parse(
                    line: String($0), token: context.state.token, session: context.session, now: now()
                )
            }
            try run(envelopes: envelopes, on: connection, context: context, now: now)
        } catch {
            // Provider hooks and fixture smoke both inherit the bridge's
            // fail-silent availability contract.
        }
        return 0
    }

    public static func defaultLivenessProbe(
        sessionID: String
    ) throws -> RemoteForegroundLivenessReport {
        #if os(Linux)
            RemoteProcessLivenessClassifier.classify(
                LinuxProcessSnapshotReader().read(sessionID: sessionID)
            )
        #else
            throw LivenessUnavailable()
        #endif
    }

    private struct LivenessUnavailable: Error {}

    private static let helperVersion = "awesomux-remote-helper/1.0.0"
    private static let defaultBrowserTimeout: TimeInterval = 30
    private static let maximumBrowserTimeout: TimeInterval = 120

    private static func parseBrowserArguments(
        _ arguments: [String]
    ) -> (url: String, timeout: TimeInterval)? {
        guard arguments.count == 2 || arguments.count == 4,
            arguments[0] == "browser-open"
        else { return nil }
        let url = arguments[1]
        guard !url.isEmpty,
            url.utf8.count <= BridgeMessage.FieldLimit.browserURL,
            URL(string: url)?.scheme != nil
        else { return nil }
        let timeout: TimeInterval
        if arguments.count == 4 {
            guard arguments[2] == "--timeout",
                let parsed = TimeInterval(arguments[3]),
                parsed.isFinite,
                (1...maximumBrowserTimeout).contains(parsed)
            else { return nil }
            timeout = parsed
        } else {
            timeout = defaultBrowserTimeout
        }
        return (url, timeout)
    }

    private static func browserFailure(
        _ reason: String,
        url: String,
        output: (String) -> Void
    ) -> Int32 {
        output("awesoMuxBridgeHelper: browser open \(reason)")
        output(copyableBrowserURL(url))
        return 1
    }

    private static func copyableBrowserURL(_ url: String) -> String {
        url.unicodeScalars.map { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format:
                String(scalar).utf8.map { String(format: "%%%02X", $0) }.joined()
            default:
                String(scalar)
            }
        }.joined()
    }

    private struct HandoffArguments {
        let session: String
        let name: String
        let expectedBytes: Int
    }

    private static func parseHandoffArguments(
        _ arguments: [String]
    ) -> HandoffArguments? {
        guard arguments.count == 7,
            arguments[0] == "receive-handoff",
            arguments[1] == "--session",
            arguments[3] == "--name",
            arguments[5] == "--expected-bytes",
            TerminalSessionID.isValid(arguments[2]),
            !arguments[4].isEmpty,
            !arguments[6].isEmpty,
            arguments[6].unicodeScalars.allSatisfy({ (0x30...0x39).contains($0.value) }),
            let expectedBytes = Int(arguments[6]),
            (0...HandoffReceiver.maximumByteCount).contains(expectedBytes)
        else {
            return nil
        }
        return HandoffArguments(session: arguments[2], name: arguments[4], expectedBytes: expectedBytes)
    }

    struct Context {
        let state: BridgeStateFile
        let session: String
    }

    private static func loadContext(
        environment: [String: String],
        readState: (String) -> BridgeStateFile?
    ) -> Context? {
        guard let path = environment["AWESOMUX_BRIDGE_STATE"], path.hasPrefix("/"),
            let session = environment["AWESOMUX_BRIDGE_SESSION"], !session.isEmpty,
            let state = readState(path)
        else {
            return nil
        }
        return Context(state: state, session: session)
    }
}

extension BridgeHelperCommand {
    public static func writeStandardOutput(_ message: String) {
        writeLine(message, to: .standardOutput)
    }

    public static func writeStandardError(_ message: String) {
        writeLine(message, to: .standardError)
    }

    private static func writeLine(_ message: String, to fileHandle: FileHandle) {
        var data = Data(message.utf8)
        data.append(0x0a)
        fileHandle.write(data)
    }
}
