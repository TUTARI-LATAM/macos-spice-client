import Foundation

/// Typed filesystem failures; `WebDAVMethods` maps them to HTTP statuses.
enum SharedDirectoryError: Error, Equatable {
    case invalidRoot
    case invalidPath
    case notFound
    case forbidden
    case notADirectory
    case isADirectory
    case alreadyExists
    case destinationExists
    case parentMissing
    case conflict
    case depthLimit
    case entryLimit
    case fileTooLarge
    case quotaExceeded
    case insufficientSpace
    case rangeNotSatisfiable
    case crossDevice
    case io(Int32)
}

/// Filesystem identity of one resource, used where raw path components are not
/// enough: APFS is normally case-insensitive and normalization-insensitive, so
/// two different-looking guest paths can resolve to the same directory or file.
/// Security-relevant decisions (is this COPY/MOVE onto the source itself or into
/// its own subtree?) therefore compare `(device, inode)`, not strings.
struct FileIdentity: Sendable, Equatable {
    let device: UInt64
    let inode: UInt64
}

enum POSIXFile {
    /// Maps `errno` to a typed error; `symlink` cases become `forbidden` because
    /// symlinks are never followed or served.
    static func error(_ code: Int32 = errno) -> SharedDirectoryError {
        switch code {
        case ENOENT: .notFound
        case ENOTDIR: .notADirectory
        case EACCES, EPERM, ELOOP, EMLINK, EFTYPE: .forbidden
        case EEXIST: .alreadyExists
        case ENOTEMPTY: .destinationExists
        case EISDIR: .isADirectory
        case ENOSPC: .insufficientSpace
        case EFBIG: .fileTooLarge
        case ENAMETOOLONG: .invalidPath
        case EXDEV: .crossDevice
        case ERANGE: .rangeNotSatisfiable
        default: .io(code)
        }
    }
}

/// Metadata for one shared resource, captured with `lstat` (never following a
/// symlink) and converted to stable HTTP/WebDAV values.
struct SharedEntry: Sendable, Equatable {
    let name: String
    let isDirectory: Bool
    let size: Int64
    let modified: Date
    let created: Date
    let etag: String
}

/// Read/write view of the user-selected folder, rooted at one directory
/// file descriptor. Every path is walked with `openat(..., O_NOFOLLOW)` so a
/// guest cannot escape the root through symlinks, absolute paths or `..`.
final class SharedDirectory {
    /// Canonical (symlink-resolved) root path. Only used for diagnostics/tests;
    /// never logged with guest data.
    let rootURL: URL
    let rootPath: String
    private let rootFD: Int32

    init(root: URL) throws {
        let canonical = root.standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonical.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else {
            throw SharedDirectoryError.invalidRoot
        }
        let fd = canonical.path.withCString { open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard fd >= 0 else { throw POSIXFile.error() }
        self.rootFD = fd
        self.rootURL = canonical
        self.rootPath = canonical.path
    }

    deinit {
        Darwin.close(rootFD)
    }

    // MARK: - Metadata

    /// `lstat` equivalent; a symlink target is never inspected.
    func entry(_ path: WebDAVPath) throws -> SharedEntry {
        if path.isRoot {
            var info = stat()
            guard fstat(rootFD, &info) == 0 else { throw POSIXFile.error() }
            return try Self.makeEntry(name: "", stat: info)
        }
        let parent = try openDirectory(Array(path.components.dropLast()))
        defer { Darwin.close(parent) }
        let name = path.components[path.components.count - 1]
        var info = stat()
        let result = name.withCString { fstatat(parent, $0, &info, AT_SYMLINK_NOFOLLOW) }
        guard result == 0 else { throw POSIXFile.error() }
        return try Self.makeEntry(name: name, stat: info)
    }

    /// Directory listing: regular files and directories only. Symlinks and
    /// special files are skipped (never followed, never listed as content).
    func children(of path: WebDAVPath, limit: Int) throws -> (entries: [SharedEntry], truncated: Bool) {
        let directory = try openDirectory(path.components)
        guard let stream = fdopendir(directory) else {
            let code = errno
            Darwin.close(directory)
            throw POSIXFile.error(code)
        }
        defer { closedir(stream) }
        let dirFD = dirfd(stream)
        var entries: [SharedEntry] = []
        while let pointer = readdir(stream) {
            guard let name = Self.direntName(pointer), name != ".", name != ".." else { continue }
            var info = stat()
            guard name.withCString({ fstatat(dirFD, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 else {
                continue  // vanished while listing
            }
            guard let entry = try? Self.makeEntry(name: name, stat: info) else { continue }
            if entries.count >= limit {
                return (entries, true)
            }
            entries.append(entry)
        }
        entries.sort { $0.name < $1.name }
        return (entries, false)
    }

    /// Opens a regular file for streaming. `range` is pre-validated against the
    /// file size by the caller, but re-checked here because the file may change.
    func openFileStream(_ path: WebDAVPath, range: HTTPRange?) throws -> (stream: SharedFileStream, entry: SharedEntry) {
        guard !path.isRoot else { throw SharedDirectoryError.isADirectory }
        let parent = try openDirectory(Array(path.components.dropLast()))
        defer { Darwin.close(parent) }
        let name = path.components[path.components.count - 1]
        var info = stat()
        guard name.withCString({ fstatat(parent, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            throw POSIXFile.error()
        }
        guard !Self.isSymlink(info), !Self.isDirectory(info) else {
            throw Self.isSymlink(info) ? SharedDirectoryError.forbidden : SharedDirectoryError.isADirectory
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw SharedDirectoryError.forbidden }

        let fd = name.withCString { openat(parent, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard fd >= 0 else { throw POSIXFile.error() }
        var opened = stat()
        guard fstat(fd, &opened) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw POSIXFile.error(code)
        }
        guard (opened.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            throw SharedDirectoryError.forbidden
        }
        let entry = try Self.makeEntry(name: name, stat: opened)
        let total = opened.st_size
        guard total >= 0 else {
            Darwin.close(fd)
            throw SharedDirectoryError.io(EIO)
        }
        var offset: Int64 = 0
        var length = total
        if let range {
            guard range.offset < total else {
                Darwin.close(fd)
                throw SharedDirectoryError.rangeNotSatisfiable
            }
            offset = range.offset
            length = min(range.length, total - offset)
        }
        let stream = SharedFileStream(fd: fd, offset: offset, length: length)
        return (stream, entry)
    }

    /// Identity of a path without following a final symlink. Returns `nil` when the
    /// path does not resolve (missing entry, symlinked parent, ...): callers use it
    /// only to *reject* unsafe combinations, so falling back to the component check
    /// on an unresolvable path is safe — the real operation reports the error.
    func identity(of path: WebDAVPath) -> FileIdentity? {
        var info = stat()
        if path.isRoot {
            guard fstat(rootFD, &info) == 0 else { return nil }
        } else {
            guard let parent = try? openDirectory(Array(path.components.dropLast())) else { return nil }
            defer { Darwin.close(parent) }
            let name = path.components[path.components.count - 1]
            guard name.withCString({ fstatat(parent, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 else {
                return nil
            }
        }
        return FileIdentity(device: UInt64(bitPattern: Int64(info.st_dev)), inode: UInt64(info.st_ino))
    }

    // MARK: - Space

    func availableSpace() -> Int64? {
        Self.availableSpace(rootFD)
    }

    static func availableSpace(_ fd: Int32) -> Int64? {
        var info = statfs()
        guard fstatfs(fd, &info) == 0 else { return nil }
        let bytes = Double(info.f_bavail) * Double(info.f_bsize)
        guard bytes.isFinite else { return nil }
        return Int64(min(bytes, Double(Int64.max)))
    }

    // MARK: - Descriptor/path helpers (module-internal for the mutation file)

    func duplicateRootFD() throws -> Int32 {
        let fd = fcntl(rootFD, F_DUPFD_CLOEXEC, 0)
        guard fd >= 0 else { throw POSIXFile.error() }
        return fd
    }

    /// Opens the directory at `components` (root when empty), walking each
    /// component with `O_NOFOLLOW | O_DIRECTORY`. Returns an owned fd.
    func openDirectory(_ components: [String]) throws -> Int32 {
        var current = try duplicateRootFD()
        for component in components {
            let next = component.withCString {
                openat(current, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            let code = errno
            guard next >= 0 else {
                // O_NOFOLLOW surfaces a symlink as ELOOP or ENOTDIR depending on
                // the platform; report it as denied rather than "not found".
                var info = stat()
                let isLink = component.withCString {
                    fstatat(current, $0, &info, AT_SYMLINK_NOFOLLOW)
                } == 0 && (info.st_mode & S_IFMT) == S_IFLNK
                Darwin.close(current)
                if isLink { throw SharedDirectoryError.forbidden }
                if code == ENOENT || code == ENOTDIR { throw SharedDirectoryError.notFound }
                throw POSIXFile.error(code)
            }
            Darwin.close(current)
            current = next
        }
        return current
    }

    static func makeEntry(name: String, stat info: stat) throws -> SharedEntry {
        if isSymlink(info) { throw SharedDirectoryError.forbidden }
        let directory = isDirectory(info)
        guard directory || (info.st_mode & S_IFMT) == S_IFREG else {
            throw SharedDirectoryError.forbidden
        }
        return SharedEntry(
            name: name,
            isDirectory: directory,
            size: info.st_size,
            modified: date(info.st_mtimespec),
            created: date(info.st_birthtimespec.tv_sec > 0 ? info.st_birthtimespec : info.st_mtimespec),
            etag: etag(info)
        )
    }

    private static func isSymlink(_ info: stat) -> Bool {
        (info.st_mode & S_IFMT) == S_IFLNK
    }

    private static func isDirectory(_ info: stat) -> Bool {
        (info.st_mode & S_IFMT) == S_IFDIR
    }

    private static func date(_ spec: timespec) -> Date {
        Date(timeIntervalSince1970: TimeInterval(spec.tv_sec) + TimeInterval(spec.tv_nsec) / 1_000_000_000)
    }

    /// Stable ETag from inode identity + size + mtime: same body, same tag, and
    /// a replaced file gets a different one without hashing contents.
    private static func etag(_ info: stat) -> String {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        func mix(_ value: UInt64) {
            var remaining = value
            for _ in 0 ..< 8 {
                hash ^= remaining & 0xFF
                hash = hash &* 0x0000_0100_0000_01B3
                remaining >>= 8
            }
        }
        mix(UInt64(bitPattern: Int64(info.st_dev)))
        mix(UInt64(info.st_ino))
        mix(UInt64(bitPattern: info.st_size))
        mix(UInt64(bitPattern: Int64(info.st_mtimespec.tv_sec)))
        mix(UInt64(bitPattern: Int64(info.st_mtimespec.tv_nsec)))
        let hex = String(hash, radix: 16)
        return "\"" + String(repeating: "0", count: max(0, 16 - hex.count)) + hex + "\""
    }

    static func direntName(_ entry: UnsafeMutablePointer<dirent>) -> String? {
        var name = entry.pointee.d_name
        return withUnsafePointer(to: &name) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                String(validatingCString: $0)
            }
        }
    }
}
