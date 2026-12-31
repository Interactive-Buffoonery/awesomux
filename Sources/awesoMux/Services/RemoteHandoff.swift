import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Darwin
import DesignSystem
import Foundation
import ImageIO
import UnicodeHygiene

enum RemoteHandoff {
    // MARK: - Types

    static let maximumByteCount = 10 * 1024 * 1024
    static let maximumReceiptByteCount = 4 * 1024
    static let maximumDecodedPixelCount = 32 * 1024 * 1024

    static func target(for executionPlan: PaneExecutionPlan) -> RemoteTarget? {
        guard case .ssh(let execution) = executionPlan, execution.persistenceOwner == .localAmx else { return nil }
        return execution.target
    }

    enum Candidate: Equatable, Sendable {
        case markdown(URL)
        case png(Data)
        case tiff(Data)
    }

    enum Failure: Error, Equatable, Sendable {
        case sourceUnavailable
        case unsupportedHelper
        case transferFailed
        case unsafeResponse
        case destinationChanged
    }

    struct Authority: Sendable {
        let appSessionID: TerminalSession.ID
        let paneID: TerminalPane.ID
        let terminalSessionID: TerminalSessionID
        let executionPlan: PaneExecutionPlan
        let remote: RemoteTarget
    }

    struct SourceSnapshot: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
        let size: Int
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
        let changedSeconds: Int64
        let changedNanoseconds: Int64

        init?(_ status: stat) {
            guard status.st_size >= 0, status.st_size <= off_t(Int.max) else { return nil }
            device = UInt64(status.st_dev)
            inode = UInt64(status.st_ino)
            size = Int(status.st_size)
            modifiedSeconds = Int64(status.st_mtimespec.tv_sec)
            modifiedNanoseconds = Int64(status.st_mtimespec.tv_nsec)
            changedSeconds = Int64(status.st_ctimespec.tv_sec)
            changedNanoseconds = Int64(status.st_ctimespec.tv_nsec)
        }
    }

    struct PreparedSource: Sendable {
        let url: URL
        let displayName: String
        let snapshot: SourceSnapshot
        let isTemporary: Bool

        var byteCount: Int { snapshot.size }

        func openValidated() throws -> Int32 {
            let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw Failure.sourceUnavailable }
            var status = stat()
            guard fstat(descriptor, &status) == 0,
                (status.st_mode & S_IFMT) == S_IFREG,
                SourceSnapshot(status) == snapshot
            else {
                close(descriptor)
                throw Failure.sourceUnavailable
            }
            return descriptor
        }

        func snapshotValidatedContents() throws -> Data {
            let descriptor = try openValidated()
            defer { close(descriptor) }

            var contents = Data(count: byteCount)
            var offset = 0
            while offset < byteCount {
                let amount = min(64 * 1024, byteCount - offset)
                let bytesRead = contents.withUnsafeMutableBytes {
                    pread(
                        descriptor,
                        $0.baseAddress!.advanced(by: offset),
                        amount,
                        off_t(offset)
                    )
                }
                if bytesRead < 0, errno == EINTR { continue }
                guard bytesRead > 0 else { throw Failure.sourceUnavailable }
                offset += bytesRead
            }

            var status = stat()
            guard fstat(descriptor, &status) == 0,
                SourceSnapshot(status) == snapshot
            else {
                throw Failure.sourceUnavailable
            }
            return contents
        }

        func cleanup() {
            if isTemporary { try? FileManager.default.removeItem(at: url) }
        }
    }

}

extension RemoteHandoff {
    // MARK: - Source Preparation

    static func prepare(_ candidate: Candidate) async throws -> PreparedSource {
        switch candidate {
        case .markdown(let url):
            let ext = url.pathExtension.lowercased()
            guard ["md", "markdown"].contains(ext) else { throw Failure.sourceUnavailable }
            return try preparedSource(at: url, isTemporary: false)

        case .png(let data):
            guard data.count <= maximumByteCount else { throw Failure.sourceUnavailable }
            return try await Task.detached(priority: .userInitiated) {
                try materializeImage(data)
            }.value

        case .tiff(let data):
            guard data.count <= maximumByteCount else { throw Failure.sourceUnavailable }
            return try await Task.detached(priority: .userInitiated) {
                guard let pixelCount = decodedPixelCount(in: data),
                    pixelCount <= maximumDecodedPixelCount,
                    let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]),
                    png.count <= maximumByteCount
                else {
                    throw Failure.sourceUnavailable
                }
                return try materializeImage(png)
            }.value
        }
    }

    private static func decodedPixelCount(in data: Data) -> Int? {
        guard
            let source = CGImageSourceCreateWithData(
                data as CFData,
                [kCGImageSourceShouldCache: false] as CFDictionary
            ),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
            let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
            width > 0,
            height > 0,
            width <= maximumDecodedPixelCount / height
        else {
            return nil
        }
        return width * height
    }

    private static func materializeImage(_ data: Data) throws -> PreparedSource {
        do {
            let url = try PastedImageFile.materialize(data)
            do {
                return try preparedSource(at: url, isTemporary: true)
            } catch {
                try? FileManager.default.removeItem(at: url)
                throw error
            }
        } catch {
            throw Failure.sourceUnavailable
        }
    }

    private static func preparedSource(at url: URL, isTemporary: Bool) throws -> PreparedSource {
        var status = stat()
        guard url.isFileURL,
            lstat(url.path, &status) == 0,
            (status.st_mode & S_IFMT) == S_IFREG,
            let snapshot = SourceSnapshot(status),
            snapshot.size <= maximumByteCount
        else {
            throw Failure.sourceUnavailable
        }
        let sanitized = UnicodeHygiene.sanitize(
            url.lastPathComponent,
            maxLength: 120,
            stripInvisibleRoutingScalars: true
        )
        return PreparedSource(
            url: url,
            displayName: sanitized.isEmpty ? "file" : sanitized,
            snapshot: snapshot,
            isTemporary: isTemporary
        )
    }

    // MARK: - Transfer

    static func transfer(
        source: PreparedSource,
        remote: RemoteTarget,
        controlPath: String,
        helperPath: String,
        sessionID: TerminalSessionID,
        executableURL: URL = URL(fileURLWithPath: "/usr/bin/ssh"),
        timeout: Duration = .seconds(90)
    ) async throws -> Data {
        try Task.checkCancellation()
        let sourceContents = try source.snapshotValidatedContents()

        let remoteCommand = [
            shellQuote(helperPath),
            "receive-handoff",
            "--session", shellQuote(sessionID.rawValue),
            "--name", shellQuote(source.displayName),
            "--expected-bytes", String(source.byteCount),
        ].joined(separator: " ")

        do {
            return try await BoundedProcessRunner.run(
                executableURL: executableURL,
                arguments: sshArguments(
                    remote: remote,
                    controlPath: controlPath,
                    remoteCommand: remoteCommand
                ),
                input: .data(sourceContents),
                maximumOutputByteCount: maximumReceiptByteCount,
                timeout: timeout
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure.transferFailed
        }
    }

    static func sshArguments(
        remote: RemoteTarget,
        controlPath: String,
        remoteCommand: String
    ) -> [String] {
        [
            "-o", "ControlMaster=auto",
            "-o", "ControlPath=\(controlPath)",
            "-o", "ControlPersist=60",
            "-o", "ServerAliveInterval=15",
            "-o", "ConnectTimeout=10",
            "--", remote.sshDestination, remoteCommand,
        ]
    }

    static func authorityMatches(_ authority: Authority, pane: TerminalPane?) -> Bool {
        pane?.id == authority.paneID
            && pane?.executionPlan == authority.executionPlan
            && pane?.terminalSessionID == authority.terminalSessionID
    }

    // MARK: - Receipt Validation

    private struct Receipt: Decodable {
        let path: String
        let bytes: Int
    }

    static func validatedReceiptPath(
        _ data: Data,
        remoteHome: String,
        sessionID: TerminalSessionID,
        expectedBytes: Int
    ) -> String? {
        guard data.count <= maximumReceiptByteCount,
            remoteHome.hasPrefix("/"),
            !UnicodeHygiene.containsUnsafePathScalars(remoteHome),
            let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
            receipt.bytes == expectedBytes,
            receipt.path.hasPrefix("/"),
            !UnicodeHygiene.containsUnsafePathScalars(receipt.path)
        else {
            return nil
        }

        let expectedDirectory = URL(fileURLWithPath: remoteHome, isDirectory: true)
            .appendingPathComponent(".awesomux", isDirectory: true)
            .appendingPathComponent("handoffs", isDirectory: true)
            .appendingPathComponent(sessionID.rawValue, isDirectory: true)
            .standardizedFileURL.path
        let standardizedPath = URL(fileURLWithPath: receipt.path).standardizedFileURL.path
        guard standardizedPath != expectedDirectory,
            standardizedPath.hasPrefix(expectedDirectory + "/")
        else {
            return nil
        }
        return standardizedPath
    }

    // MARK: - Presentation

    @MainActor
    static var confirmationProvider:
        @MainActor (
            _ remote: RemoteTarget,
            _ displayName: String,
            _ proposedDirectory: String,
            _ window: NSWindow?
        ) async -> Bool = presentConfirmation

    @MainActor
    static var failurePresenter: @MainActor (Failure, NSWindow?) -> Void = presentFailure

    @MainActor
    static func presentBusy(window: NSWindow?) {
        if window?.attachedSheet != nil {
            NSSound.beep()
            TerminalAccessibilityAnnouncer.announce(
                String(localized: "A file transfer is already in progress", comment: "Remote handoff busy accessibility status")
            )
            return
        }
        AppDialog.notice(String(localized: "A file transfer is already in progress"), in: window)
    }

    @MainActor
    private static func presentConfirmation(
        remote: RemoteTarget,
        displayName: String,
        proposedDirectory: String,
        window: NSWindow?
    ) async -> Bool {
        guard let window else { return false }
        let configuration = AwModalConfiguration(
            title: String(localized: "Transfer file to \(remote.sshDestination)?"),
            body: String(localized: "Transfer \(displayName) to \(proposedDirectory)"),
            confirmTitle: String(localized: "Transfer"), cancelTitle: String(localized: "Cancel"),
            confirmAccessibilityLabel: String(localized: "Transfer file to declared SSH destination"),
            keyboardHint: String(localized: "Press ⌘Return to transfer. Return or Esc cancels."), isConfirmDestructive: false)
        return await AppDialog.confirm(configuration, on: window) == .OK
    }

    @MainActor
    private static func presentFailure(_ failure: Failure, window: NSWindow?) {
        let title: String
        var detail = ""
        switch failure {
        case .unsupportedHelper:
            title = String(localized: "Remote file transfer is unsupported", comment: "Remote handoff unsupported error title")
            detail = String(
                localized: "The declared destination does not have a compatible awesoMux helper.",
                comment: "Remote handoff unsupported error body")
        case .sourceUnavailable:
            title = String(localized: "The source is unavailable or changed", comment: "Remote handoff source error title")
        case .unsafeResponse:
            title = String(
                localized: "The remote helper returned an unsafe response", comment: "Remote handoff unsafe response error title")
        case .destinationChanged:
            title = String(localized: "The destination changed or closed", comment: "Remote handoff destination error title")
        case .transferFailed:
            title = String(localized: "Remote file transfer failed", comment: "Remote handoff transfer error title")
        }
        AppDialog.notice(title, detail, in: window)
    }

    private static func shellQuote(_ value: String) -> String {
        value.isEmpty ? "''" : "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
