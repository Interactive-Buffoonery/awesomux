import Foundation
import Testing

private let packageDirectory = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()

public let packageResourcesURL = packageDirectory.appending(path: "Resources", directoryHint: .isDirectory)

public func packageRootURL() throws -> URL {
    let manifest = packageDirectory.appendingPathComponent("Package.swift")
    try #require(
        FileManager.default.fileExists(atPath: manifest.path),
        "Package.swift not found at \(manifest.path); check the location of PackageRoot.swift"
    )
    return packageDirectory
}
