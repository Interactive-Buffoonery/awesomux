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
    static func downloadData(from url: URL) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw Failure.releaseArtifactUnavailable
        }
        return data
    }

    static func downloadFile(from url: URL) async throws -> URL {
        let (temporaryURL, response) = try await URLSession.shared.download(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw Failure.releaseArtifactUnavailable
        }
        return temporaryURL
    }

    static func bundledHelperURL(
        executableURL: URL? = Bundle.main.executableURL
    ) -> URL? {
        executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent(helperName)
    }

    static func prepareBundledHelper(at url: URL) async throws -> PreparedHelper {
        let preparation = Task.detached(priority: .userInitiated) {
            try prepareBundledHelperSynchronously(at: url)
        }
        return try await withTaskCancellationHandler {
            try await preparation.value
        } onCancel: {
            preparation.cancel()
        }
    }

    private static func prepareBundledHelperSynchronously(at url: URL) throws -> PreparedHelper {
        var status = stat()
        guard url.isFileURL,
            url.path.hasPrefix("/"),
            lstat(url.path, &status) == 0,
            (status.st_mode & S_IFMT) == S_IFREG,
            status.st_size > 0,
            status.st_size <= off_t(maximumHelperByteCount),
            status.st_mode & (S_IXUSR | S_IXGRP | S_IXOTH) != 0,
            let snapshot = RemoteHandoff.SourceSnapshot(status)
        else {
            throw Failure.bundledHelperUnavailable
        }

        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Failure.bundledHelperUnavailable }
        defer { close(descriptor) }

        var hasher = SHA256()
        var offset = 0
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while offset < snapshot.size {
            try Task.checkCancellation()
            let amount = min(buffer.count, snapshot.size - offset)
            let bytesRead = buffer.withUnsafeMutableBytes {
                pread(descriptor, $0.baseAddress, amount, off_t(offset))
            }
            if bytesRead < 0, errno == EINTR { continue }
            guard bytesRead > 0 else { throw Failure.bundledHelperUnavailable }
            hasher.update(data: Data(buffer.prefix(bytesRead)))
            offset += bytesRead
        }

        var finalStatus = stat()
        guard fstat(descriptor, &finalStatus) == 0,
            RemoteHandoff.SourceSnapshot(finalStatus) == snapshot
        else {
            throw Failure.bundledHelperUnavailable
        }

        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return PreparedHelper(url: url, snapshot: snapshot, sha256: digest)
    }

    static func capability(
        remote: RemoteTarget,
        controlPath: String,
        helperPath: String,
        requiredProtocols: [String] = requiredProtocols,
        execChannel: @escaping BridgeDoctorSignals.ExecChannel = { command, stdin in
            try await BridgeExecChannel.run(command: command, stdin: stdin)
        }
    ) async throws -> Capability {
        let command = AmxBackend.bridgeHelperVersionCommand(
            controlPath: controlPath,
            remote: remote,
            helperPath: helperPath
        )
        let data: Data
        do {
            data = try await execChannel(command, nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as BoundedProcessRunner.ExecError {
            switch error {
            case .nonzeroExit(127):
                return .missing
            case .nonzeroExit(255), .spawnFailed, .timedOut, .outputTooLarge, .inputFailed:
                return .probeFailed
            case .nonzeroExit:
                return .incompatible
            }
        } catch {
            return .probeFailed
        }

        let output = probeText(data)
        let compatible = BridgeDoctorSignals.compatibleProtocols(
            helperVersionOutput: output,
            appSupported: Set(Self.requiredProtocols + livenessRequiredProtocols + browserRequiredProtocols)
        )
        return Set(requiredProtocols).isSubset(of: compatible) ? .supported : .incompatible
    }

    static func additionalSSHCapability(
        remote: RemoteTarget,
        controlPath: String,
        helperPath: String,
        includeBrowser: Bool = false,
        execChannel: @escaping BridgeDoctorSignals.ExecChannel = { command, stdin in
            try await BridgeExecChannel.run(command: command, stdin: stdin)
        }
    ) async throws -> Capability {
        let protocols =
            requiredProtocols + livenessRequiredProtocols
            + (includeBrowser ? browserRequiredProtocols : [])
        let capability = try await capability(
            remote: remote,
            controlPath: controlPath,
            helperPath: helperPath,
            requiredProtocols: protocols,
            execChannel: execChannel
        )
        guard includeBrowser, capability == .supported else { return capability }
        return try await browserWrapperCapability(
            remote: remote, controlPath: controlPath, helperPath: helperPath, execChannel: execChannel
        )
    }

    static func browserCapability(
        remote: RemoteTarget,
        controlPath: String,
        helperPath: String,
        execChannel: @escaping BridgeDoctorSignals.ExecChannel = { command, stdin in
            try await BridgeExecChannel.run(command: command, stdin: stdin)
        }
    ) async throws -> Capability {
        let protocolCapability = try await capability(
            remote: remote,
            controlPath: controlPath,
            helperPath: helperPath,
            requiredProtocols: browserRequiredProtocols,
            execChannel: execChannel
        )
        guard protocolCapability == .supported else { return protocolCapability }
        return try await browserWrapperCapability(
            remote: remote, controlPath: controlPath, helperPath: helperPath, execChannel: execChannel
        )
    }

    private static func browserWrapperCapability(
        remote: RemoteTarget,
        controlPath: String,
        helperPath: String,
        execChannel: @escaping BridgeDoctorSignals.ExecChannel
    ) async throws -> Capability {
        do {
            _ = try await execChannel(
                AmxBackend.browserHelperCheckCommand(
                    controlPath: controlPath,
                    remote: remote,
                    helperPath: helperPath
                ),
                nil
            )
            return .supported
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as BoundedProcessRunner.ExecError {
            switch error {
            case .nonzeroExit(1), .nonzeroExit(127):
                return .incompatible
            case .nonzeroExit(255), .spawnFailed, .timedOut, .outputTooLarge, .inputFailed:
                return .probeFailed
            case .nonzeroExit:
                return .incompatible
            }
        } catch {
            return .probeFailed
        }
    }

    static func browserWrapperPath(helperPath: String) -> String {
        helperPath + "-browser"
    }

    static func probePlatform(
        remote: RemoteTarget,
        controlPath: String,
        executableURL: URL = URL(fileURLWithPath: "/usr/bin/ssh"),
        timeout: Duration = .seconds(15)
    ) async throws -> Platform {
        let output: Data
        do {
            output = try await BoundedProcessRunner.run(
                executableURL: executableURL,
                arguments: RemoteHandoff.sshArguments(
                    remote: remote,
                    controlPath: controlPath,
                    remoteCommand: platformProbeCommand
                ),
                input: .data(Data()),
                maximumOutputByteCount: maximumOutputByteCount,
                timeout: timeout
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as BoundedProcessRunner.ExecError {
            if case .nonzeroExit(let status) = error, status != 255 {
                throw Failure.unsupportedPlatform
            }
            throw Failure.platformProbeFailed
        } catch {
            throw Failure.platformProbeFailed
        }
        guard let platform = supportedPlatform(output) else {
            throw Failure.unsupportedPlatform
        }
        return platform
    }

    // A malformed byte in a kernel release or unrelated protocol line must
    // not discard the other fields. Every required token still matches exactly.
    private static func probeText(_ data: Data) -> String {
        if let text = String(data: data, encoding: .utf8) { return text }
        var decoder = UTF8()
        var bytes = data.makeIterator()
        var repaired = ""
        while true {
            switch decoder.decode(&bytes) {
            case .scalarValue(let scalar): repaired.unicodeScalars.append(scalar)
            case .error: repaired.unicodeScalars.append(.replacementCharacter)
            case .emptyInput: return repaired
            }
        }
    }

    static func supportedPlatform(_ output: Data) -> Platform? {
        let text = probeText(output)
        let lines =
            text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.count == 3 else { return nil }
        switch lines[0] {
        case "Darwin":
            guard let major = Int(lines[1].split(separator: ".", maxSplits: 1).first ?? ""),
                major >= 15,
                lines[2] == "arm64"
            else {
                return nil
            }
            return .macOSArm64
        case "Linux":
            guard let architecture = LinuxArchitecture(rawValue: lines[2]) else { return nil }
            return .linux(architecture)
        default:
            return nil
        }
    }
}
