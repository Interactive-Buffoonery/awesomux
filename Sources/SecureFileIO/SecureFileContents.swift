import Foundation

// MARK: - Errors and results

public enum SecureFileReadError: Error, Equatable, Sendable {
    case unreadable
    case notRegularFile
    case wrongOwner
    case tooLarge
}

/// Controls whether a caller deliberately accepts a symlink at the final path
/// component. Intermediate path components are resolved once and then opened
/// without following any later replacements.
public enum SecureFileSymlinkPolicy: Sendable {
    case resolve
    case rejectFinalComponent
}

public struct SecureFileContents: Equatable, Sendable {
    public let resolvedURL: URL
    public let identity: SecureFileIdentity
    public let data: Data
}

public struct SecureFileIdentity: Equatable, Sendable {
    public let device: UInt64
    public let inode: UInt64
}

public struct SecureFileSuffix: Equatable, Sendable {
    public let data: Data
    public let startOffset: UInt64
    public let precedingByte: UInt8?
}
