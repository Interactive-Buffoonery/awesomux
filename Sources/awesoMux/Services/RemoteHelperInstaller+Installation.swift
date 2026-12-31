import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import CryptoKit
import Darwin
import DesignSystem
import Foundation
import SwiftUI
import UnicodeHygiene

extension RemoteHelperInstaller {
    static func install(
        helper: PreparedHelper,
        remote: RemoteTarget,
        controlPath: String,
        remoteHome: String,
        requiredProtocols: [String] = requiredProtocols,
        executableURL: URL = URL(fileURLWithPath: "/usr/bin/ssh"),
        timeout: Duration = .seconds(90)
    ) async throws {
        guard remoteHome.hasPrefix("/"),
            !UnicodeHygiene.containsUnsafePathScalars(remoteHome),
            (1...maximumHelperByteCount).contains(helper.byteCount),
            helper.sha256.count == 64,
            helper.sha256.unicodeScalars.allSatisfy({
                (0x30...0x39).contains($0.value) || (0x61...0x66).contains($0.value)
            })
        else {
            throw Failure.installationFailed
        }

        let descriptor = try helper.openValidated()
        defer { close(descriptor) }

        let output: Data
        do {
            output = try await BoundedProcessRunner.run(
                executableURL: executableURL,
                arguments: RemoteHandoff.sshArguments(
                    remote: remote,
                    controlPath: controlPath,
                    remoteCommand: bootstrapCommand(
                        remoteHome: remoteHome,
                        expectedBytes: helper.byteCount,
                        sha256: helper.sha256,
                        requiredProtocols: requiredProtocols
                    )
                ),
                input: .descriptor(descriptor, byteCount: helper.byteCount),
                maximumOutputByteCount: maximumOutputByteCount,
                timeout: timeout
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure.installationFailed
        }

        guard let response = String(data: output, encoding: .utf8) else { throw Failure.installationFailed }
        if response == successToken || response == successToken + "\n" {
            return
        }
        if response == unsafeRemoteLayoutToken || response == unsafeRemoteLayoutToken + "\n" {
            throw Failure.unsafeRemoteLayout
        }
        throw Failure.installationFailed
    }

    static let platformProbeCommand =
        "/bin/sh -c "
        + shellQuote(
            "kernel=$(/usr/bin/uname -s) || exit 1; printf '%s\\n' \"$kernel\"; if [ \"$kernel\" = Darwin ]; then /usr/bin/sw_vers -productVersion; else /usr/bin/uname -r; fi; /usr/bin/uname -m"
        )

    static func bootstrapCommand(
        remoteHome: String,
        expectedBytes: Int,
        sha256: String,
        requiredProtocols: [String] = requiredProtocols
    ) -> String {
        "/bin/sh -c "
            + shellQuote(
                bootstrapScript(
                    remoteHome: remoteHome,
                    expectedBytes: expectedBytes,
                    sha256: sha256,
                    requiredProtocols: requiredProtocols
                )
            )
    }

    private static var layoutChecks: [String] {
        [
            "fail_unsafe_layout() { /bin/cat >/dev/null; printf '%s\\n' \(shellQuote(unsafeRemoteLayoutToken)); exit 0; }",
            "uid=$(/usr/bin/id -u) || exit 1",
            "stat_owner() { if stat_value=$(/usr/bin/stat -f '%u' \"$1\" 2>/dev/null); then printf '%s\\n' \"$stat_value\"; else /usr/bin/stat -c '%u' \"$1\" 2>/dev/null; fi; }",
            "stat_mode() { if stat_value=$(/usr/bin/stat -f '%Lp' \"$1\" 2>/dev/null); then printf '%s\\n' \"$stat_value\"; else /usr/bin/stat -c '%a' \"$1\" 2>/dev/null; fi; }",
            "stat_size() { if stat_value=$(/usr/bin/stat -f '%z' \"$1\" 2>/dev/null); then printf '%s\\n' \"$stat_value\"; else /usr/bin/stat -c '%s' \"$1\" 2>/dev/null; fi; }",
            "[ -d \"$home\" ] && [ ! -L \"$home\" ] || fail_unsafe_layout",
            "[ \"$(stat_owner \"$home\")\" = \"$uid\" ] || fail_unsafe_layout",
            "ensure_private_dir() { dir=$1; if [ -e \"$dir\" ] || [ -L \"$dir\" ]; then [ ! -L \"$dir\" ] && [ -d \"$dir\" ] || fail_unsafe_layout; else /bin/mkdir -m 700 \"$dir\" || exit 1; fi; [ \"$(stat_owner \"$dir\")\" = \"$uid\" ] && [ \"$(stat_mode \"$dir\")\" = 700 ] || fail_unsafe_layout; }",
            "ensure_private_dir \"$awesomux_dir\"",
            "ensure_private_dir \"$bin_dir\"",
            "if [ -e \"$destination\" ] || [ -L \"$destination\" ]; then [ ! -L \"$destination\" ] && [ -f \"$destination\" ] && [ \"$(stat_owner \"$destination\")\" = \"$uid\" ] || fail_unsafe_layout; fi",
            "if [ -e \"$browser_wrapper\" ] || [ -L \"$browser_wrapper\" ]; then [ ! -L \"$browser_wrapper\" ] && [ -f \"$browser_wrapper\" ] && [ \"$(stat_owner \"$browser_wrapper\")\" = \"$uid\" ] || fail_unsafe_layout; fi",
        ]
    }

    static func bootstrapScript(
        remoteHome: String,
        expectedBytes: Int,
        sha256: String,
        requiredProtocols: [String] = requiredProtocols
    ) -> String {
        let destinationPath = BridgeAttachDecision.helperPath(remoteHome: remoteHome)
        let browserWrapperPath = browserWrapperPath(helperPath: destinationPath)
        let binDirectoryPath = (destinationPath as NSString).deletingLastPathComponent
        let awesomuxDirectoryPath = (binDirectoryPath as NSString).deletingLastPathComponent
        let home = shellQuote(remoteHome)
        let awesomuxDirectory = shellQuote(awesomuxDirectoryPath)
        let binDirectory = shellQuote(binDirectoryPath)
        let destination = shellQuote(destinationPath)
        let browserWrapper = shellQuote(browserWrapperPath)
        let temporaryTemplate = shellQuote(binDirectoryPath + "/.helper.XXXXXXXX")
        let wrapperTemporaryTemplate = shellQuote(binDirectoryPath + "/.browser.XXXXXXXX")
        let wrapperContents = "#!/bin/sh\nexec " + shellQuote(destinationPath) + " browser-open \"$@\""
        // GNU stat can emit stdout before rejecting BSD flags; discard failed probe output.
        var commands = [
            "umask 077",
            "home=\(home)",
            "awesomux_dir=\(awesomuxDirectory)",
            "bin_dir=\(binDirectory)",
            "destination=\(destination)",
            "browser_wrapper=\(browserWrapper)",
        ]
        commands.append(contentsOf: layoutChecks)
        commands.append(contentsOf: [
            "tmp=$(/usr/bin/mktemp \(temporaryTemplate)) || exit 1",
            "wrapper_tmp=$(/usr/bin/mktemp \(wrapperTemporaryTemplate)) || exit 1",
            "trap '/bin/rm -f \"$tmp\" \"$wrapper_tmp\"' EXIT",
            "trap 'exit 1' HUP INT TERM",
            "/bin/chmod 700 \"$tmp\" || exit 1",
            "/bin/cat > \"$tmp\" || exit 1",
            "[ \"$(stat_size \"$tmp\")\" = \(expectedBytes) ] || exit 1",
            "if [ -x /usr/bin/shasum ]; then actual=$(/usr/bin/shasum -a 256 \"$tmp\"); elif [ -x /usr/bin/sha256sum ]; then actual=$(/usr/bin/sha256sum \"$tmp\"); else exit 1; fi",
            "[ \"${actual%% *}\" = \(shellQuote(sha256)) ] || exit 1",
            "version=$(\"$tmp\" --version 2>/dev/null) || exit 1",
        ])
        commands.append(
            contentsOf: requiredProtocols.map {
                "printf '%s\\n' \"$version\" | /usr/bin/grep -Fqx \(shellQuote($0)) || exit 1"
            })
        commands.append(contentsOf: [
            "/usr/bin/printf '%s\n' \(shellQuote(wrapperContents)) > \"$wrapper_tmp\" || exit 1",
            "/bin/chmod 700 \"$wrapper_tmp\" || exit 1",
            "/bin/mv -f \"$tmp\" \"$destination\" || exit 1",
            "/bin/mv -f \"$wrapper_tmp\" \"$browser_wrapper\" || exit 1",
            "trap - EXIT HUP INT TERM",
            "printf '%s\\n' \(shellQuote(successToken))",
        ])
        return commands.joined(separator: "; ")
    }

    enum HandoffHelperOutcome: Equatable {
        case readyToTransfer
        case retryPaste
        case cancelled
    }

    @MainActor
    static func prepareHandoffHelper(
        destination: Destination,
        window: NSWindow?,
        authorityIsCurrent: @escaping @MainActor () -> Bool,
        version: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
        capabilityProbe: @escaping @MainActor (RemoteTarget, String, String) async throws -> Capability = {
            try await capability(remote: $0, controlPath: $1, helperPath: $2)
        },
        platformProbe: @escaping @MainActor (RemoteTarget, String) async throws -> Platform = {
            try await probePlatform(remote: $0, controlPath: $1)
        },
        acquisition: @escaping @MainActor (Platform, String) async throws -> AcquiredHelper = {
            try await acquireHelper(for: $0, version: $1)
        },
        confirmation: (@MainActor (ApprovalAction, RemoteTarget, NSWindow?) async -> Bool)? = nil,
        installOperation: @escaping @MainActor (PreparedHelper, RemoteTarget, String, String) async throws -> Void = {
            try await install(helper: $0, remote: $1, controlPath: $2, remoteHome: $3)
        },
        successPresentation: @escaping @MainActor (NSWindow?) -> Void = {
            presentSuccess(window: $0)
        }
    ) async throws -> HandoffHelperOutcome {
        let remote = destination.remote
        let controlPath = destination.controlPath
        let helperPath = destination.helperPath
        try checkAuthority(authorityIsCurrent)
        let capability = try await capabilityProbe(remote, controlPath, helperPath)
        try checkAuthority(authorityIsCurrent)
        guard let action = capability.approvalAction else {
            if capability == .supported { return .readyToTransfer }
            throw Failure.helperProbeFailed
        }
        guard installPolicy(remote) != .neverAsk else { return .cancelled }
        let platform = try await platformProbe(remote, controlPath)
        try checkAuthority(authorityIsCurrent)
        var progress: AwModal?
        defer { progress?.finish(.stop) }
        let outcome = try await performApprovedInstallation(
            acquisition: {
                if let window { progress = presentInstallProgress(remote: remote, window: window) }
                return try await acquisition(platform, version)
            },
            action: action,
            destination: destination,
            window: window,
            authorityIsCurrent: authorityIsCurrent,
            confirmation: confirmation ?? { action, remote, window in
                await presentConfirmation(action: action, remote: remote, window: window, platform: platform)
            },
            installOperation: installOperation,
            capabilityProbe: capabilityProbe,
            successPresentation: successPresentation
        )
        // Installing a helper does not approve transferring the captured clipboard item.
        return outcome == .installed ? .retryPaste : .cancelled
    }

    @MainActor
    static func checkAuthority(_ authorityIsCurrent: @MainActor () -> Bool) throws {
        try Task.checkCancellation()
        guard authorityIsCurrent() else {
            throw RemoteHandoff.Failure.destinationChanged
        }
    }
}
