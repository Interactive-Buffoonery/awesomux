import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import CryptoKit
import Darwin
import DesignSystem
import Foundation
import SwiftUI
import UnicodeHygiene

enum RemoteHelperInstaller {
    @MainActor static var installPolicy: (RemoteTarget) -> WorkspaceConfig.RemoteHelperInstallPolicy = { _ in .ask }

    @MainActor
    static func approveInstallation(
        policy: @MainActor () -> WorkspaceConfig.RemoteHelperInstallPolicy,
        confirmation: @MainActor () async -> Bool
    ) async -> Bool {
        switch policy() {
        case .neverAsk: return false
        case .alwaysInstall: return true
        case .ask:
            let approved = await confirmation()
            return approved && policy() != .neverAsk
        }
    }

    static let helperName = "awesoMuxBridgeHelper"
    static let remoteRelativePath = BridgeAttachDecision.helperPath(remoteHome: "~")
    static let maximumHelperByteCount = 200 * 1024 * 1024
    static let maximumOutputByteCount = 4 * 1024
    static let successToken = "AWESOMUX_HELPER_INSTALLED"
    static let unsafeRemoteLayoutToken = "AWESOMUX_HELPER_UNSAFE_REMOTE_LAYOUT"
    static let bridgeRequiredProtocols = [AmxBackend.bridgeProtocolVersion]
    static let browserRequiredProtocols = ["awesomux-browser-v1"]
    static let handoffRequiredProtocols = ["awesomux-handoff-v1"]
    static let livenessRequiredProtocols = ["awesomux-liveness-v1"]
    static let requiredProtocols = bridgeRequiredProtocols + handoffRequiredProtocols

    enum Failure: Error, Equatable, Sendable {
        case helperProbeFailed
        case unsupportedPlatform
        case platformProbeFailed
        case bundledHelperUnavailable
        case unsafeRemoteLayout
        case installationFailed
        case verificationFailed
        case installedHelperIncompatible
        case releaseArtifactUnavailable
        case releaseArtifactChecksumMismatch
    }

    enum Capability: Equatable, Sendable {
        case supported
        case missing
        case incompatible
        case probeFailed

        var approvalAction: ApprovalAction? {
            switch self {
            case .missing:
                .install
            case .incompatible:
                .update
            case .supported, .probeFailed:
                nil
            }
        }
    }

    enum ApprovalAction: Equatable, Sendable {
        case install
        case update
    }

    enum Platform: Equatable, Sendable {
        case macOSArm64
        case linux(LinuxArchitecture)
    }

    enum LinuxArchitecture: String, Equatable, Sendable {
        case aarch64
        case intel64 = "x86_64"
    }

    struct FeatureCapabilities: Equatable, Sendable {
        let bridge: Bool
        let handoff: Bool
        let liveness: Bool
        let browser: Bool

        init(protocols: Set<String>) {
            bridge = Set(bridgeRequiredProtocols).isSubset(of: protocols)
            handoff = Set(handoffRequiredProtocols).isSubset(of: protocols)
            liveness = Set(livenessRequiredProtocols).isSubset(of: protocols)
            browser = Set(browserRequiredProtocols).isSubset(of: protocols)
        }
    }

    static func featureCapabilities(helperVersionOutput: String) -> FeatureCapabilities {
        FeatureCapabilities(
            protocols: BridgeDoctorSignals.compatibleProtocols(
                helperVersionOutput: helperVersionOutput,
                appSupported: Set(requiredProtocols + livenessRequiredProtocols + browserRequiredProtocols)
            )
        )
    }

    enum WorkflowOutcome: Equatable, Sendable {
        case cancelled
        case installed
    }

    struct PreparedHelper: Sendable {
        let url: URL
        let snapshot: RemoteHandoff.SourceSnapshot
        let sha256: String

        var byteCount: Int { snapshot.size }

        func openValidated() throws -> Int32 {
            let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw Failure.bundledHelperUnavailable }
            var status = stat()
            guard fstat(descriptor, &status) == 0,
                (status.st_mode & S_IFMT) == S_IFREG,
                RemoteHandoff.SourceSnapshot(status) == snapshot
            else {
                close(descriptor)
                throw Failure.bundledHelperUnavailable
            }
            return descriptor
        }
    }

    struct AcquiredHelper: Sendable {
        let prepared: PreparedHelper
        let cleanupDirectory: URL?

        func cleanup(fileManager: FileManager = .default) {
            guard let cleanupDirectory else { return }
            try? fileManager.removeItem(at: cleanupDirectory)
        }
    }

    struct ReleaseArtifact: Equatable, Sendable {
        let binaryURL: URL
        let checksumURL: URL
        let filename: String
    }

    typealias DataDownload = @Sendable (URL) async throws -> Data
    typealias FileDownload = @Sendable (URL) async throws -> URL

    static func releaseArtifact(
        version: String,
        architecture: LinuxArchitecture
    ) -> ReleaseArtifact? {
        let components = version.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 3,
            components.allSatisfy({
                !$0.isEmpty && $0.utf8.allSatisfy { (0x30...0x39).contains($0) }
            })
        else {
            return nil
        }
        let filename = "awesomux-bridge-helper-linux-\(architecture.rawValue)"
        guard
            let binaryURL = URL(
                string: "https://github.com/Interactive-Buffoonery/awesomux/releases/download/v\(version)/\(filename)"
            )
        else {
            return nil
        }
        return ReleaseArtifact(
            binaryURL: binaryURL,
            checksumURL: binaryURL.appendingPathExtension("sha256"),
            filename: filename
        )
    }

    static func parseReleaseChecksum(_ data: Data, expectedFilename: String) -> String? {
        guard data.count <= 4 * 1024,
            let line = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !line.contains("\n"),
            !line.contains("\r")
        else {
            return nil
        }
        let fields = line.split(whereSeparator: \.isWhitespace)
        guard fields.count == 2 else { return nil }
        let digest = String(fields[0])
        let filename = String(fields[1]).trimmingPrefix("*")
        guard filename == expectedFilename,
            digest.count == 64,
            digest.unicodeScalars.allSatisfy({
                (0x30...0x39).contains($0.value) || (0x61...0x66).contains($0.value)
            })
        else {
            return nil
        }
        return digest
    }
}
