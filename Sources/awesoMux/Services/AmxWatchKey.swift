import AwesoMuxConfig
import CryptoKit
import Darwin
import Foundation

/// The launch file survives app restarts so retained managed daemons keep their Watch key.
enum AmxWatchKey {
    private static let filename = "watch-key"
    private static let length = 32

    static func prepareFile() -> URL? {
        withDirectory(create: true) { directory, fileDescriptor in
            switch read(from: fileDescriptor) {
            case .key: break
            case .invalid: return nil
            case .missing:
                let temp = ".\(UUID().uuidString)"
                let file = openat(fileDescriptor, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard file >= 0 else { return nil }
                defer {
                    close(file)
                    unlinkat(fileDescriptor, temp, 0)
                }
                let written = SymmetricKey(size: .bits256).withUnsafeBytes { bytes in
                    Darwin.write(file, bytes.baseAddress, bytes.count)
                }
                guard written == length, fchmod(file, 0o600) == 0, fsync(file) == 0 else { return nil }
                // Publish a complete key once, even when two launchers start together.
                guard linkat(fileDescriptor, temp, fileDescriptor, filename, 0) == 0 || errno == EEXIST,
                    case .key = read(from: fileDescriptor)
                else { return nil }
            }
            return directory.appendingPathComponent(filename)
        }
    }

    static func read() -> Data? {
        withDirectory(create: false) { _, fileDescriptor in
            guard case .key(let value) = read(from: fileDescriptor) else { return nil }
            return value
        }
    }

    private enum ReadResult {
        case missing, invalid, key(Data)
    }

    private static func read(from directory: Int32) -> ReadResult {
        let fileDescriptor = openat(directory, filename, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fileDescriptor >= 0 else { return errno == ENOENT ? .missing : .invalid }
        defer { close(fileDescriptor) }
        var info = stat()
        guard fstat(fileDescriptor, &info) == 0, info.st_uid == geteuid(),
            info.st_mode & (S_IFMT | 0o7777) == (S_IFREG | 0o600), info.st_size == length
        else { return .invalid }
        var data = Data(count: length)
        let count = data.withUnsafeMutableBytes { Darwin.read(fileDescriptor, $0.baseAddress, $0.count) }
        return count == length ? .key(data) : .invalid
    }

    private static func withDirectory<Value>(create: Bool, _ operation: (URL, Int32) -> Value?) -> Value? {
        let support = AppRuntimeProfile.current.supportDirectoryURL
        let directory = support.appendingPathComponent("ManagedSessions", isDirectory: true)
        if create {
            do { try FileManager.default.createOwnerOnlyDirectory(at: support) } catch { return nil }
            if mkdir(directory.path, 0o700) != 0, errno != EEXIST { return nil }
        }
        let fileDescriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fileDescriptor >= 0 else { return nil }
        defer { close(fileDescriptor) }
        var info = stat()
        guard fstat(fileDescriptor, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else { return nil }
        return operation(directory, fileDescriptor)
    }
}
