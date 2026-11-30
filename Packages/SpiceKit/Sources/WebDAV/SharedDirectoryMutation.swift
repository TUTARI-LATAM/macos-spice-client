import Foundation

/// `COPY` Depth header values we implement (RFC 4918 §9.8.3).
enum SharedCopyDepth: Sendable, Equatable {
    case zero
    case one
    case infinity

    var recursionLevels: Int {
        switch self {
        case .zero: 0
        case .one: 1
        case .infinity: Int.max
        }
    }

    init?(header: String?) {
        guard let header else {
            self = .infinity  // default for collections
            return
        }
        switch header.trimmingCharacters(in: .whitespaces).lowercased() {
        case "0": self = .zero
        case "1": self = .one
        case "infinity": self = .infinity
        default: return nil
        }
    }
}

struct SharedCopyResult: Sendable, Equatable {
    let bytesCopied: Int
    let entriesCreated: Int
}

/// Filesystem mutations (PUT target, MKCOL, DELETE, MOVE, COPY).
///
/// Everything is done relative to directory file descriptors with
/// `O_NOFOLLOW`, so symlinks are never followed. Recursive operations are
/// bounded by the caller's entry/depth/byte budgets and pre-scan before mutating.
extension SharedDirectory {
    // MARK: - PUT target

    /// Creates the temp-file writer for `path`. `directoryFD` ownership moves to
    /// the writer.
    func writeTarget(
        _ path: WebDAVPath,
        replaceAllowed: Bool,
        expectedLength: Int?,
        maxBytes: Int,
        freeSpaceReserveBytes: Int64
    ) throws -> SharedFileWriter {
        guard !path.isRoot else { throw SharedDirectoryError.forbidden }
        guard path.components.count <= WebDAVLimit.maxDepth else { throw SharedDirectoryError.depthLimit }
        let parentComponents = Array(path.components.dropLast())
        let targetName = path.components[path.components.count - 1]
        let parent: Int32
        do {
            parent = try openDirectory(parentComponents)
        } catch SharedDirectoryError.notFound {
            throw SharedDirectoryError.parentMissing
        }

        do {
            var info = stat()
            let exists = targetName.withCString { fstatat(parent, $0, &info, AT_SYMLINK_NOFOLLOW) } == 0
            if exists {
                if (info.st_mode & S_IFMT) == S_IFLNK { throw SharedDirectoryError.forbidden }
                if (info.st_mode & S_IFMT) == S_IFDIR { throw SharedDirectoryError.isADirectory }
                guard (info.st_mode & S_IFMT) == S_IFREG else { throw SharedDirectoryError.forbidden }
                if !replaceAllowed { throw SharedDirectoryError.destinationExists }
            }
            if let available = Self.availableSpace(parent) {
                let needed = Int64(expectedLength ?? 0)
                guard needed <= Int64.max - freeSpaceReserveBytes else {
                    throw SharedDirectoryError.fileTooLarge
                }
                if available < freeSpaceReserveBytes + needed {
                    throw SharedDirectoryError.insufficientSpace
                }
            }
        } catch {
            Darwin.close(parent)
            throw error
        }
        // Ownership of `parent` moves to the writer (closed on failure too).
        return try makeWriter(
            directoryFD: parent,
            targetName: targetName,
            replaceAllowed: replaceAllowed,
            maxBytes: maxBytes,
            freeSpaceReserveBytes: freeSpaceReserveBytes
        )
    }

    /// Opens a temp-file writer; `directoryFD` ownership moves to the writer.
    func makeWriter(
        directoryFD: Int32,
        targetName: String,
        replaceAllowed: Bool,
        maxBytes: Int,
        freeSpaceReserveBytes: Int64
    ) throws -> SharedFileWriter {
        var createdFD: Int32 = -1
        var tempName = ""
        for _ in 0 ..< 4 {
            let candidate = Self.tempName(for: targetName)
            let fd = candidate.withCString {
                openat(directoryFD, $0,
                       O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            }
            if fd >= 0 {
                createdFD = fd
                tempName = candidate
                break
            }
            if errno != EEXIST {
                let code = errno
                Darwin.close(directoryFD)
                throw POSIXFile.error(code)
            }
        }
        guard createdFD >= 0 else {
            Darwin.close(directoryFD)
            throw SharedDirectoryError.alreadyExists
        }
        let fd = createdFD
        return SharedFileWriter(
            directoryFD: directoryFD,
            tempName: tempName,
            targetName: targetName,
            replaceAllowed: replaceAllowed,
            maxBytes: maxBytes,
            freeSpaceReserveBytes: freeSpaceReserveBytes,
            fd: fd
        )
    }

    // MARK: - MKCOL

    func makeDirectory(_ path: WebDAVPath) throws {
        guard !path.isRoot else { throw SharedDirectoryError.forbidden }
        guard path.components.count <= WebDAVLimit.maxDepth else { throw SharedDirectoryError.depthLimit }
        let parent: Int32
        do {
            parent = try openDirectory(Array(path.components.dropLast()))
        } catch SharedDirectoryError.notFound {
            throw SharedDirectoryError.parentMissing
        }
        defer { Darwin.close(parent) }
        let name = path.components[path.components.count - 1]
        let result = name.withCString { mkdirat(parent, $0, mode_t(0o755)) }
        guard result == 0 else {
            if errno == EEXIST { throw SharedDirectoryError.alreadyExists }
            if errno == ENOENT { throw SharedDirectoryError.parentMissing }
            throw POSIXFile.error()
        }
    }

    // MARK: - DELETE

    /// Recursively deletes `path` (the root is never deletable). A bounded
    /// pre-scan rejects over-limit trees before anything is removed.
    func remove(_ path: WebDAVPath, maxEntries: Int, maxDepth: Int) throws {
        guard !path.isRoot else { throw SharedDirectoryError.forbidden }
        let entry = try entry(path)
        let parent = try openDirectory(Array(path.components.dropLast()))
        defer { Darwin.close(parent) }
        let name = path.components[path.components.count - 1]

        if !entry.isDirectory {
            let result = name.withCString { unlinkat(parent, $0, 0) }
            guard result == 0 else { throw POSIXFile.error() }
            return
        }

        // Pre-scan: fail before deleting anything if the tree is too large.
        var budget = maxEntries
        try scanTree(parent: parent, name: name, depth: 0, budget: &budget, maxDepth: maxDepth)
        let fd = name.withCString {
            openat(parent, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else { throw POSIXFile.error() }
        do {
            try removeContents(directoryFD: fd, depth: 0, maxDepth: maxDepth)
        } catch {
            Darwin.close(fd)
            throw error
        }
        Darwin.close(fd)
        let result = name.withCString { unlinkat(parent, $0, AT_REMOVEDIR) }
        guard result == 0 else { throw POSIXFile.error() }
    }

    private func scanTree(
        parent: Int32,
        name: String,
        depth: Int,
        budget: inout Int,
        maxDepth: Int
    ) throws {
        guard depth <= maxDepth else { throw SharedDirectoryError.depthLimit }
        let fd = name.withCString {
            openat(parent, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else { throw POSIXFile.error() }
        guard let stream = fdopendir(fd) else {
            let code = errno
            Darwin.close(fd)
            throw POSIXFile.error(code)
        }
        defer { closedir(stream) }
        let dirFD = dirfd(stream)
        while let pointer = readdir(stream) {
            guard let childName = Self.direntName(pointer), childName != ".", childName != ".." else { continue }
            budget -= 1
            if budget < 0 { throw SharedDirectoryError.entryLimit }
            var info = stat()
            guard childName.withCString({ fstatat(dirFD, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 else { continue }
            if (info.st_mode & S_IFMT) == S_IFDIR {
                try scanTree(parent: dirFD, name: childName, depth: depth + 1, budget: &budget, maxDepth: maxDepth)
            }
        }
    }

    private func removeContents(directoryFD: Int32, depth: Int, maxDepth: Int) throws {
        guard depth <= maxDepth else { throw SharedDirectoryError.depthLimit }
        let scanFD = fcntl(directoryFD, F_DUPFD_CLOEXEC, 0)
        guard scanFD >= 0, let stream = fdopendir(scanFD) else {
            if scanFD >= 0 { Darwin.close(scanFD) }
            throw POSIXFile.error()
        }
        let dirFD = dirfd(stream)
        // Collect names and types while the stream (and its fd) is open; the
        // fd returned by fdopendir is closed by closedir.
        var children: [(name: String, directory: Bool)] = []
        while let pointer = readdir(stream) {
            guard let name = Self.direntName(pointer), name != ".", name != ".." else { continue }
            var info = stat()
            let ok = name.withCString { fstatat(dirFD, $0, &info, AT_SYMLINK_NOFOLLOW) } == 0
            children.append((name, ok && (info.st_mode & S_IFMT) == S_IFDIR))
        }
        closedir(stream)
        for child in children {
            let name = child.name
            if child.directory {
                let childFD = name.withCString {
                    openat(directoryFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
                guard childFD >= 0 else { throw POSIXFile.error() }
                do {
                    try removeContents(directoryFD: childFD, depth: depth + 1, maxDepth: maxDepth)
                    Darwin.close(childFD)
                    let result = name.withCString { unlinkat(directoryFD, $0, AT_REMOVEDIR) }
                    guard result == 0 else { throw POSIXFile.error() }
                } catch {
                    Darwin.close(childFD)
                    throw error
                }
            } else {
                let result = name.withCString { unlinkat(directoryFD, $0, 0) }
                guard result == 0 else { throw POSIXFile.error() }
            }
        }
    }

    // MARK: - MOVE

    /// Atomic rename within the shared tree. Returns `true` when an existing
    /// destination was replaced (204) and `false` when it was created (201).
    /// Cross-device moves are refused (no copy+delete fallback).
    func move(_ from: WebDAVPath, to: WebDAVPath, overwriteAllowed: Bool) throws -> Bool {
        guard !from.isRoot, !to.isRoot else { throw SharedDirectoryError.forbidden }
        guard from.components.count <= WebDAVLimit.maxDepth,
              to.components.count <= WebDAVLimit.maxDepth
        else { throw SharedDirectoryError.depthLimit }
        guard !isDescendant(to, of: from) else { throw SharedDirectoryError.conflict }

        let sourceParent = try openDirectory(Array(from.components.dropLast()))
        defer { Darwin.close(sourceParent) }
        let destinationParent: Int32
        do {
            destinationParent = try openDirectory(Array(to.components.dropLast()))
        } catch SharedDirectoryError.notFound {
            throw SharedDirectoryError.parentMissing
        }
        defer { Darwin.close(destinationParent) }

        let sourceName = from.components[from.components.count - 1]
        let destinationName = to.components[to.components.count - 1]

        var sourceInfo = stat()
        guard sourceName.withCString({ fstatat(sourceParent, $0, &sourceInfo, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            throw POSIXFile.error()
        }
        guard (sourceInfo.st_mode & S_IFMT) != S_IFLNK else { throw SharedDirectoryError.forbidden }

        try rejectSelfReferentialOperation(from: from, to: to)

        var destinationInfo = stat()
        let destinationExists = destinationName.withCString {
            fstatat(destinationParent, $0, &destinationInfo, AT_SYMLINK_NOFOLLOW)
        } == 0
        if destinationExists && !overwriteAllowed {
            throw SharedDirectoryError.destinationExists
        }
        let result = sourceName.withCString { oldName in
            destinationName.withCString { newName in
                renameat(sourceParent, oldName, destinationParent, newName)
            }
        }
        guard result == 0 else {
            if errno == EXDEV { throw SharedDirectoryError.crossDevice }
            throw POSIXFile.error()
        }
        return destinationExists
    }

    // MARK: - COPY

    func copy(
        from: WebDAVPath,
        to: WebDAVPath,
        depth: SharedCopyDepth,
        overwriteAllowed: Bool,
        maxEntries: Int,
        maxDepth: Int,
        maxBytes: Int,
        maxFileWriteBytes: Int,
        freeSpaceReserveBytes: Int64
    ) throws -> SharedCopyResult {
        guard !from.isRoot, !to.isRoot else { throw SharedDirectoryError.forbidden }
        guard to.components.count <= min(maxDepth, WebDAVLimit.maxDepth) else {
            throw SharedDirectoryError.depthLimit
        }
        guard !isDescendant(to, of: from) else { throw SharedDirectoryError.conflict }

        let sourceEntry = try entry(from)
        try rejectSelfReferentialOperation(from: from, to: to)
        let destinationParent: Int32
        do {
            destinationParent = try openDirectory(Array(to.components.dropLast()))
        } catch SharedDirectoryError.notFound {
            throw SharedDirectoryError.parentMissing
        }
        defer { Darwin.close(destinationParent) }
        let destinationName = to.components[to.components.count - 1]

        var info = stat()
        let destinationExists = destinationName.withCString {
            fstatat(destinationParent, $0, &info, AT_SYMLINK_NOFOLLOW)
        } == 0
        if destinationExists {
            if !overwriteAllowed { throw SharedDirectoryError.destinationExists }
        }

        // Validate the whole source against the entry/byte/file budgets *before*
        // mutating anything. Without this, an over-budget tree was copied until the
        // limit was hit and the partial files stayed behind uncounted (session
        // quota bypass, and an overwritten destination was already deleted).
        let plannedBytes = try validateCopySource(
            from: from,
            to: to,
            sourceEntry: sourceEntry,
            depth: depth,
            maxEntries: maxEntries,
            maxBytes: maxBytes,
            maxFileWriteBytes: maxFileWriteBytes
        )
        // Refuse up front when the copy cannot fit on the volume. The per-file check
        // in copyRegularFile stays as the mid-copy guard, but by then the destination
        // is already gone.
        if let available = Self.availableSpace(destinationParent),
           Int64(plannedBytes) > available - freeSpaceReserveBytes
        {
            throw SharedDirectoryError.insufficientSpace
        }

        if destinationExists {
            try remove(to, maxEntries: maxEntries, maxDepth: maxDepth)
        }

        var context = CopyContext(
            entriesRemaining: maxEntries,
            bytesRemaining: maxBytes,
            maxFileWriteBytes: maxFileWriteBytes,
            freeSpaceReserveBytes: freeSpaceReserveBytes
        )

        if sourceEntry.isDirectory {
            let result = destinationName.withCString { mkdirat(destinationParent, $0, mode_t(0o755)) }
            guard result == 0 else {
                if errno == EEXIST { throw SharedDirectoryError.alreadyExists }
                throw POSIXFile.error()
            }
            context.entriesCreated += 1
            if depth.recursionLevels > 0 {
                let sourceFD = try openDirectory(from.components)
                defer { Darwin.close(sourceFD) }
                let destinationFD = try openDirectory(to.components)
                defer { Darwin.close(destinationFD) }
                try copyContents(
                    sourceFD: sourceFD,
                    destinationFD: destinationFD,
                    destinationComponents: to.components,
                    remainingLevels: depth.recursionLevels,
                    context: &context
                )
            }
        } else {
            let sourceParent = try openDirectory(Array(from.components.dropLast()))
            defer { Darwin.close(sourceParent) }
            try copyRegularFile(
                sourceParent: sourceParent,
                sourceName: from.components[from.components.count - 1],
                destinationParent: destinationParent,
                destinationName: destinationName,
                context: &context
            )
            context.entriesCreated += 1
        }
        return SharedCopyResult(bytesCopied: context.bytesCopied, entriesCreated: context.entriesCreated)
    }

    /// Read-only pre-scan mirroring what `copyContents`/`copyRegularFile` will
    /// create. It counts every directory entry (symlinks included, as the copier
    /// does), recurses only as deep as requested, checks each file size and the
    /// total copied bytes. Runs before the destination is touched, so an
    /// over-budget COPY cannot delete the destination or leave uncounted files.
    private func validateCopySource(
        from: WebDAVPath,
        to: WebDAVPath,
        sourceEntry: SharedEntry,
        depth: SharedCopyDepth,
        maxEntries: Int,
        maxBytes: Int,
        maxFileWriteBytes: Int
    ) throws -> Int {
        var remainingEntries = maxEntries - 1  // the destination collection/file itself
        guard remainingEntries >= 0 else { throw SharedDirectoryError.entryLimit }
        var remainingBytes = maxBytes
        if sourceEntry.isDirectory {
            guard depth.recursionLevels > 0 else { return 0 }
            try validateCopyContents(
                source: from,
                destinationDepth: to.components.count,
                remainingLevels: depth.recursionLevels,
                maxFileWriteBytes: maxFileWriteBytes,
                remainingEntries: &remainingEntries,
                remainingBytes: &remainingBytes
            )
            return maxBytes - remainingBytes
        } else {
            let size = sourceEntry.size
            guard size >= 0 else { throw SharedDirectoryError.io(EIO) }
            guard size <= Int64(maxFileWriteBytes) else { throw SharedDirectoryError.fileTooLarge }
            guard size <= Int64(remainingBytes) else { throw SharedDirectoryError.quotaExceeded }
            return Int(size)
        }
    }

    private func validateCopyContents(
        source: WebDAVPath,
        destinationDepth: Int,
        remainingLevels: Int,
        maxFileWriteBytes: Int,
        remainingEntries: inout Int,
        remainingBytes: inout Int
    ) throws {
        let directoryFD = try openDirectory(source.components)
        guard let stream = fdopendir(directoryFD) else {
            let code = errno
            Darwin.close(directoryFD)
            throw POSIXFile.error(code)
        }
        let dirFD = dirfd(stream)
        do {
            while let pointer = readdir(stream) {
                guard let name = Self.direntName(pointer), name != ".", name != ".." else { continue }
                remainingEntries -= 1
                if remainingEntries < 0 { throw SharedDirectoryError.entryLimit }
                guard destinationDepth + 1 <= WebDAVLimit.maxDepth else {
                    throw SharedDirectoryError.depthLimit
                }
                var info = stat()
                guard name.withCString({ fstatat(dirFD, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 else {
                    continue
                }
                let type = info.st_mode & S_IFMT
                if type == S_IFLNK {
                    continue  // skipped by the real pass as well
                } else if type == S_IFDIR {
                    if remainingLevels > 1 {
                        try validateCopyContents(
                            source: WebDAVPath(components: source.components + [name], trailingSlash: true),
                            destinationDepth: destinationDepth + 1,
                            remainingLevels: remainingLevels - 1,
                            maxFileWriteBytes: maxFileWriteBytes,
                            remainingEntries: &remainingEntries,
                            remainingBytes: &remainingBytes
                        )
                    }
                } else if type == S_IFREG {
                    let size = info.st_size
                    guard size >= 0 else { throw SharedDirectoryError.io(EIO) }
                    guard size <= Int64(maxFileWriteBytes) else { throw SharedDirectoryError.fileTooLarge }
                    guard size <= Int64(remainingBytes) else { throw SharedDirectoryError.quotaExceeded }
                    remainingBytes -= Int(size)
                }
            }
        } catch {
            closedir(stream)
            throw error
        }
        closedir(stream)
    }

    private func copyContents(
        sourceFD: Int32,
        destinationFD: Int32,
        destinationComponents: [String],
        remainingLevels: Int,
        context: inout CopyContext
    ) throws {
        guard remainingLevels > 0 else { return }
        let scanFD = fcntl(sourceFD, F_DUPFD_CLOEXEC, 0)
        guard scanFD >= 0, let stream = fdopendir(scanFD) else {
            if scanFD >= 0 { Darwin.close(scanFD) }
            throw POSIXFile.error()
        }
        let dirFD = dirfd(stream)
        var children: [(name: String, mode: mode_t)] = []
        while let pointer = readdir(stream) {
            guard let name = Self.direntName(pointer), name != ".", name != ".." else { continue }
            var info = stat()
            guard name.withCString({ fstatat(dirFD, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 else {
                continue
            }
            children.append((name, info.st_mode & S_IFMT))
        }
        closedir(stream)

        for child in children {
            let name = child.name
            context.entriesRemaining -= 1
            if context.entriesRemaining < 0 { throw SharedDirectoryError.entryLimit }
            guard destinationComponents.count + 1 <= WebDAVLimit.maxDepth else {
                throw SharedDirectoryError.depthLimit
            }
            // Symlinks and special files are never copied or followed.
            guard child.mode != S_IFLNK else { continue }
            if child.mode == S_IFDIR {
                let result = name.withCString { mkdirat(destinationFD, $0, mode_t(0o755)) }
                guard result == 0 else {
                    if errno == EEXIST { throw SharedDirectoryError.alreadyExists }
                    throw POSIXFile.error()
                }
                context.entriesCreated += 1
                if remainingLevels > 1 {
                    let childSourceFD = name.withCString {
                        openat(sourceFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    }
                    guard childSourceFD >= 0 else { throw POSIXFile.error() }
                    let childDestinationFD = name.withCString {
                        openat(destinationFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    }
                    guard childDestinationFD >= 0 else {
                        Darwin.close(childSourceFD)
                        throw POSIXFile.error()
                    }
                    do {
                        try copyContents(
                            sourceFD: childSourceFD,
                            destinationFD: childDestinationFD,
                            destinationComponents: destinationComponents + [name],
                            remainingLevels: remainingLevels - 1,
                            context: &context
                        )
                    } catch {
                        Darwin.close(childSourceFD)
                        Darwin.close(childDestinationFD)
                        throw error
                    }
                    Darwin.close(childSourceFD)
                    Darwin.close(childDestinationFD)
                }
            } else if child.mode == S_IFREG {
                try copyRegularFile(
                    sourceParent: sourceFD,
                    sourceName: name,
                    destinationParent: destinationFD,
                    destinationName: name,
                    context: &context
                )
                context.entriesCreated += 1
            }
        }
    }

    private func copyRegularFile(
        sourceParent: Int32,
        sourceName: String,
        destinationParent: Int32,
        destinationName: String,
        context: inout CopyContext
    ) throws {
        let sourceFD = sourceName.withCString {
            openat(sourceParent, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard sourceFD >= 0 else { throw POSIXFile.error() }
        defer { Darwin.close(sourceFD) }
        var info = stat()
        guard fstat(sourceFD, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw POSIXFile.error()
        }
        let size = info.st_size
        guard size >= 0 else { throw SharedDirectoryError.io(EIO) }
        let sizeInt = Int(min(size, Int64(Int.max)))
        if sizeInt > context.maxFileWriteBytes { throw SharedDirectoryError.fileTooLarge }
        guard sizeInt <= context.bytesRemaining else { throw SharedDirectoryError.quotaExceeded }
        if let available = Self.availableSpace(destinationParent),
           available < context.freeSpaceReserveBytes + Int64(sizeInt)
        {
            throw SharedDirectoryError.insufficientSpace
        }

        let writerDirectory = fcntl(destinationParent, F_DUPFD_CLOEXEC, 0)
        guard writerDirectory >= 0 else { throw POSIXFile.error() }
        // makeWriter owns writerDirectory on success and failure.
        let writer = try makeWriter(
            directoryFD: writerDirectory,
            targetName: destinationName,
            replaceAllowed: false,
            maxBytes: min(context.maxFileWriteBytes, context.bytesRemaining),
            freeSpaceReserveBytes: context.freeSpaceReserveBytes
        )

        var copied = 0
        do {
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while copied < sizeInt {
                let want = min(buffer.count, sizeInt - copied)
                let count = buffer.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return pread(sourceFD, base, want, off_t(copied))
                }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXFile.error()
                }
                if count == 0 { throw SharedDirectoryError.io(ENODATA) }
                try writer.write(buffer[0 ..< count])
                copied += count
            }
            _ = try writer.finish()
        } catch {
            writer.abort()
            throw error
        }
        context.bytesCopied += copied
        context.bytesRemaining -= copied
    }

    private func isDescendant(_ candidate: WebDAVPath, of parent: WebDAVPath) -> Bool {
        guard candidate.components.count > parent.components.count else { return false }
        for (index, component) in parent.components.enumerated() where candidate.components[index] != component {
            return false
        }
        return true
    }

    /// Rejects COPY/MOVE whose destination is the source itself or lies inside the
    /// source's tree, or (when it exists) contains the source.
    ///
    /// The component comparison above cannot see filesystem aliases: APFS is
    /// normally case-insensitive and normalization-insensitive, so `/Dir`, `/dir`
    /// and a differently normalized spelling can be the same directory. COPY with
    /// `Overwrite: T` deletes the destination before copying, so an alias would
    /// delete the source and then report 404 or even 204 after destroying data.
    /// RFC 4918 §9.8.5/§9.9.2 require 403 when source and destination are the same
    /// resource; containment keeps the existing 409.
    private func rejectSelfReferentialOperation(from: WebDAVPath, to: WebDAVPath) throws {
        guard let source = identity(of: from) else { return }
        let destination = identity(of: to)
        if destination == source { throw SharedDirectoryError.forbidden }
        if containsIdentity(source, amongAncestorsOf: to) {
            throw SharedDirectoryError.conflict
        }
        if let destination, containsIdentity(destination, amongAncestorsOf: from) {
            throw SharedDirectoryError.conflict
        }
    }

    /// True when `identity` is the root or one of the directory ancestors of `path`,
    /// i.e. `path` is inside that resource's tree.
    private func containsIdentity(_ identity: FileIdentity, amongAncestorsOf path: WebDAVPath) -> Bool {
        if self.identity(of: WebDAVPath(components: [], trailingSlash: true)) == identity { return true }
        var components: [String] = []
        for component in path.components.dropLast() {
            components.append(component)
            if self.identity(of: WebDAVPath(components: components, trailingSlash: true)) == identity {
                return true
            }
        }
        return false
    }
}

private struct CopyContext {
    var entriesRemaining: Int
    var bytesRemaining: Int
    var maxFileWriteBytes: Int
    let freeSpaceReserveBytes: Int64
    var entriesCreated = 0
    var bytesCopied = 0
}

extension SharedDirectory {
    /// Temp name in the target directory: hidden, unique, and always within
    /// `NAME_MAX` even for a maximum-length destination name.
    static func tempName(for target: String) -> String {
        var base = target
        if base.utf8.count > 180 {
            var bytes = Array(base.utf8.prefix(180))
            while !bytes.isEmpty, String(bytes: bytes, encoding: .utf8) == nil {
                bytes.removeLast()
            }
            base = String(decoding: bytes, as: UTF8.self)
        }
        return ".\(base).spice-part-\(UUID().uuidString)"
    }
}
