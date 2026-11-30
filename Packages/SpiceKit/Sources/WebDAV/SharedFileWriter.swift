import Foundation

/// Atomic write target: body bytes go to `.<name>.spice-part-<uuid>` in the
/// destination directory and are renamed over the target only on `finish()`.
/// An aborted/failed write never exposes a partial file under the real name.
///
/// The temp name is created with `O_CREAT | O_EXCL | O_NOFOLLOW`, and the rename
/// is `renameatx_np(RENAME_EXCL)` when overwriting is not allowed, so the
/// overwrite policy is enforced without a check-then-use race.
final class SharedFileWriter {
    private let directoryFD: Int32
    private let tempName: String
    private let targetName: String
    private let replaceAllowed: Bool
    private let maxBytes: Int
    private let freeSpaceReserveBytes: Int64
    private var fd: Int32
    private var written = 0
    private var closed = false
    private var nextSpaceCheck = 8 * 1024 * 1024

    init(
        directoryFD: Int32,
        tempName: String,
        targetName: String,
        replaceAllowed: Bool,
        maxBytes: Int,
        freeSpaceReserveBytes: Int64,
        fd: Int32
    ) {
        self.directoryFD = directoryFD
        self.tempName = tempName
        self.targetName = targetName
        self.replaceAllowed = replaceAllowed
        self.maxBytes = maxBytes
        self.freeSpaceReserveBytes = freeSpaceReserveBytes
        self.fd = fd
    }

    var bytesWritten: Int { written }

    func write(_ bytes: ArraySlice<UInt8>) throws {
        guard !closed else { throw SharedDirectoryError.io(EBADF) }
        let chunk = Array(bytes)
        guard written <= maxBytes - chunk.count else { throw SharedDirectoryError.fileTooLarge }
        var offset = 0
        try chunk.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while offset < chunk.count {
                let count = Darwin.write(fd, base + offset, chunk.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw errno == ENOSPC ? SharedDirectoryError.insufficientSpace
                        : SharedDirectoryError.io(errno)
                }
                offset += count
            }
        }
        written += chunk.count
        if written >= nextSpaceCheck {
            nextSpaceCheck += 8 * 1024 * 1024
            guard let available = SharedDirectory.availableSpace(directoryFD) else { return }
            if available < freeSpaceReserveBytes {
                throw SharedDirectoryError.insufficientSpace
            }
        }
    }

    /// Commits the temp file with an atomic rename. Returns `true` when an
    /// existing target was replaced (204) and `false` when a new file was
    /// created (201).
    func finish() throws -> Bool {
        guard !closed else { throw SharedDirectoryError.io(EBADF) }
        closed = true
        let closeResult = Darwin.close(fd)
        fd = -1
        guard closeResult == 0 else {
            unlinkTemp()
            closeDirectory()
            throw SharedDirectoryError.io(errno)
        }

        let replaced = exists(targetName)
        let renameResult: Int32
        if replaceAllowed {
            renameResult = tempName.withCString { oldName in
                targetName.withCString { newName in
                    renameat(directoryFD, oldName, directoryFD, newName)
                }
            }
        } else {
            renameResult = tempName.withCString { oldName in
                targetName.withCString { newName in
                    renameatx_np(directoryFD, oldName, directoryFD, newName, UInt32(RENAME_EXCL))
                }
            }
        }
        guard renameResult == 0 else {
            let code = errno
            unlinkTemp()
            closeDirectory()
            if code == EEXIST || code == ENOTEMPTY { throw SharedDirectoryError.destinationExists }
            if code == EISDIR { throw SharedDirectoryError.isADirectory }
            throw POSIXFile.error(code)
        }
        closeDirectory()
        return replaced
    }

    /// Removes the temp file and releases the directory fd. Idempotent.
    func abort() {
        guard !closed else { return }
        closed = true
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        unlinkTemp()
        closeDirectory()
    }

    private func unlinkTemp() {
        _ = tempName.withCString { unlinkat(directoryFD, $0, 0) }
    }

    private func closeDirectory() {
        if directoryFD >= 0 {
            Darwin.close(directoryFD)
        }
    }

    private func exists(_ name: String) -> Bool {
        var info = stat()
        return name.withCString { fstatat(directoryFD, $0, &info, AT_SYMLINK_NOFOLLOW) } == 0
    }

    deinit { abort() }
}
