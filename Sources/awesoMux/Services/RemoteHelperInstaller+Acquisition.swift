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
    private enum DownloadResult: Sendable {
        case checksum(Data)
        case binary(URL)
    }

    static func acquireHelper(
        for platform: Platform,
        version: String,
        executableURL: URL? = Bundle.main.executableURL,
        dataDownload: @escaping DataDownload = downloadData,
        fileDownload: @escaping FileDownload = downloadFile,
        fileManager: FileManager = .default
    ) async throws -> AcquiredHelper {
        switch platform {
        case .macOSArm64:
            guard let url = bundledHelperURL(executableURL: executableURL) else {
                throw Failure.bundledHelperUnavailable
            }
            return AcquiredHelper(
                prepared: try await prepareBundledHelper(at: url),
                cleanupDirectory: nil
            )
        case .linux(let architecture):
            guard let artifact = releaseArtifact(version: version, architecture: architecture) else {
                throw Failure.releaseArtifactUnavailable
            }
            return try await acquireRelease(artifact, dataDownload: dataDownload, fileDownload: fileDownload, fileManager: fileManager)
        }
    }

    private static func downloadRelease(
        _ artifact: ReleaseArtifact, dataDownload: @escaping DataDownload, fileDownload: @escaping FileDownload, downloadedFile: inout URL?
    ) async throws -> (Data, URL) {
        let checksumData: Data
        let downloadedURL: URL
        do {
            checksumData = try await withThrowingTaskGroup(of: DownloadResult.self) { group in
                group.addTask { .checksum(try await dataDownload(artifact.checksumURL)) }
                group.addTask { .binary(try await fileDownload(artifact.binaryURL)) }
                var checksum: Data?
                do {
                    while let result = try await group.next() {
                        switch result {
                        case .checksum(let data): checksum = data
                        case .binary(let url): downloadedFile = url
                        }
                    }
                } catch {
                    group.cancelAll()
                    // Drain completed siblings so their temporary files retain a cleanup owner.
                    while let result = await group.nextResult() {
                        if case .success(.binary(let url)) = result { downloadedFile = url }
                    }
                    throw error
                }
                try Task.checkCancellation()
                guard let checksum else { throw Failure.releaseArtifactUnavailable }
                return checksum
            }
            guard let file = downloadedFile else { throw Failure.releaseArtifactUnavailable }
            downloadedURL = file
            return (checksumData, downloadedURL)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure.releaseArtifactUnavailable
        }
    }

    private static func acquireRelease(
        _ artifact: ReleaseArtifact, dataDownload: @escaping DataDownload, fileDownload: @escaping FileDownload, fileManager: FileManager
    ) async throws -> AcquiredHelper {
        var downloadedFile: URL?
        defer {
            if let downloadedFile { try? fileManager.removeItem(at: downloadedFile) }
        }
        let (checksumData, downloadedURL) = try await downloadRelease(
            artifact, dataDownload: dataDownload, fileDownload: fileDownload, downloadedFile: &downloadedFile)
        guard
            let expectedDigest = parseReleaseChecksum(
                checksumData,
                expectedFilename: artifact.filename
            )
        else {
            try? fileManager.removeItem(at: downloadedURL)
            throw Failure.releaseArtifactChecksumMismatch
        }

        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("awesomux-linux-helper-\(UUID().uuidString)", isDirectory: true)
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            let localURL = directory.appendingPathComponent(artifact.filename)
            try fileManager.moveItem(at: downloadedURL, to: localURL)
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: localURL.path)
            let prepared = try await prepareBundledHelper(at: localURL)
            guard prepared.sha256 == expectedDigest else {
                throw Failure.releaseArtifactChecksumMismatch
            }
            return AcquiredHelper(prepared: prepared, cleanupDirectory: directory)
        } catch is CancellationError {
            try? fileManager.removeItem(at: directory)
            try? fileManager.removeItem(at: downloadedURL)
            throw CancellationError()
        } catch let failure as Failure {
            try? fileManager.removeItem(at: directory)
            try? fileManager.removeItem(at: downloadedURL)
            throw failure
        } catch {
            try? fileManager.removeItem(at: directory)
            try? fileManager.removeItem(at: downloadedURL)
            throw Failure.releaseArtifactUnavailable
        }
    }
}
