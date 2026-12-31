import AwesoMuxCore
import Darwin
import Foundation

extension LayoutPresetStore {
    // MARK: - Directory validation

    /// Walks `<root>/.awesomux/layouts`, requiring every EXISTING component to
    /// be a real (non-symlink) directory and optionally creating missing ones.
    /// Because component names come from a fixed list and preset names from the
    /// no-separator allowlist, passing this validation proves the final path
    /// cannot escape `root` — no resolved-prefix comparison needed.
    static func validatedLayoutsDirectory(
        root: URL,
        fileManager: FileManager,
        createIfMissing: Bool
    ) throws -> URL {
        var current = root
        for component in directoryComponents {
            current = current.appendingPathComponent(component, isDirectory: true)
            if let type = try? fileManager.attributesOfItem(atPath: current.path)[.type]
                as? FileAttributeType
            {
                guard type == .typeDirectory else {
                    throw PresetError.directoryUnavailable
                }
            } else if createIfMissing {
                try fileManager.createDirectory(
                    at: current,
                    withIntermediateDirectories: false
                )
                // Re-check after creation: if something raced a symlink into
                // place, refuse rather than write through it.
                guard
                    (try? fileManager.attributesOfItem(atPath: current.path)[.type]
                        as? FileAttributeType) == .typeDirectory
                else {
                    throw PresetError.directoryUnavailable
                }
            } else {
                throw PresetError.directoryUnavailable
            }
        }
        return current
    }

    // MARK: - Descriptor-relative file I/O

    /// Pins `<root>/.awesomux/layouts` by descriptor via a component-by-component
    /// `openat` walk, each hop with `O_NOFOLLOW`. Opening the full joined path
    /// in one `open()` call only guards its FINAL component — an intermediate
    /// component (`.awesomux` itself) swapped for a symlink between
    /// `validatedLayoutsDirectory` returning and that single call would still
    /// be followed. Walking hop-by-hop from `root` closes that gap too.
    static func openDirectoryDescriptor(root: URL) throws -> Int32 {
        var currentDescriptor = root.path.withCString {
            Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard currentDescriptor >= 0 else {
            throw PresetError.directoryUnavailable
        }
        for component in directoryComponents {
            let nextDescriptor = component.withCString {
                Darwin.openat(
                    currentDescriptor,
                    $0,
                    O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
                )
            }
            close(currentDescriptor)
            guard nextDescriptor >= 0 else {
                throw PresetError.directoryUnavailable
            }
            currentDescriptor = nextDescriptor
        }
        return currentDescriptor
    }

    /// Writes `data` to `finalName` inside `directoryDescriptor` via a
    /// temp-file-then-`renameat` swap, both resolved relative to the same
    /// pinned directory fd. `rename` replaces the destination directory entry
    /// atomically without following it even if that entry is a symlink, so
    /// this is safe regardless of what (if anything) currently sits at
    /// `finalName`.
    static func writePresetData(
        _ data: Data,
        directoryDescriptor: Int32,
        finalName: String,
        replaceExisting: Bool
    ) throws {
        let tempName = finalName + ".tmp-" + UUID().uuidString

        let tempDescriptor = tempName.withCString {
            Darwin.openat(
                directoryDescriptor,
                $0,
                O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                0o600
            )
        }
        guard tempDescriptor >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        let writeError = writeBytes(data, to: tempDescriptor)
        close(tempDescriptor)

        if let writeError {
            // Best-effort cleanup — the write itself already failed, so a
            // failed unlink here has no better error to surface.
            _ = tempName.withCString { unlinkat(directoryDescriptor, $0, 0) }
            throw writeError
        }

        let saveError = tempName.withCString { tempPointer -> Int32 in
            finalName.withCString { finalPointer in
                // The name may have appeared since validation or while the editor was open.
                if replaceExisting {
                    return Darwin.renameat(directoryDescriptor, tempPointer, directoryDescriptor, finalPointer) == 0 ? 0 : errno
                }
                let result = Darwin.renameatx_np(
                    directoryDescriptor, tempPointer, directoryDescriptor, finalPointer, UInt32(RENAME_EXCL))
                guard result != 0 else { return 0 }
                let renameError = errno
                guard renameError == ENOTSUP else { return renameError }
                // Some volumes support hard links but not exclusive rename.
                // Linking the completed file still fails if the name exists.
                let linked = Darwin.linkat(directoryDescriptor, tempPointer, directoryDescriptor, finalPointer, 0)
                guard linked == 0 else { return errno }
                _ = unlinkat(directoryDescriptor, tempPointer, 0)
                return 0
            }
        }
        guard saveError == 0 else {
            let error = NSError(domain: NSPOSIXErrorDomain, code: Int(saveError))
            _ = tempName.withCString { unlinkat(directoryDescriptor, $0, 0) }
            throw error
        }
    }

    /// Reads exactly `size` bytes (the size `fstat` already measured) from
    /// `descriptor` via `pread`, so a file that grows after that `fstat`
    /// still can't yield more bytes than were validated against
    /// `maxPresetBytes`.
    static func readPresetData(from descriptor: Int32, size: Int) throws -> Data {
        guard size > 0 else { return Data() }
        var buffer = [UInt8](repeating: 0, count: size)
        var totalRead = 0
        while totalRead < size {
            let bytesRead = buffer.withUnsafeMutableBytes { rawBuffer -> Int in
                pread(
                    descriptor,
                    rawBuffer.baseAddress!.advanced(by: totalRead),
                    size - totalRead,
                    off_t(totalRead)
                )
            }
            if bytesRead < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            if bytesRead == 0 { break }  // file shrank mid-read; stop at what's there
            totalRead += bytesRead
        }
        return Data(buffer[0..<totalRead])
    }
    private static func writeBytes(_ data: Data, to tempDescriptor: Int32) -> Error? {
        var writeError: Error?
        data.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) in
            guard var pointer = rawBuffer.baseAddress, rawBuffer.count > 0 else { return }
            var remaining = rawBuffer.count
            while remaining > 0 {
                let bytesWritten = Darwin.write(tempDescriptor, pointer, remaining)
                if bytesWritten < 0 {
                    if errno == EINTR { continue }
                    writeError = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    return
                }
                pointer = pointer.advanced(by: bytesWritten)
                remaining -= bytesWritten
            }
        }
        return writeError
    }
}
