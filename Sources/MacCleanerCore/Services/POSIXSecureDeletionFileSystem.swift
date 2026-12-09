import Darwin
import Foundation

struct POSIXSecureDeletionFileSystem: SecureDeletionFileSystem {
    private let directoryOpenFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW

    func openDirectory(path: String) throws -> Int32 {
        let fd = Darwin.open(path, directoryOpenFlags)
        guard fd >= 0 else {
            throw Self.error(operation: "open", path: path)
        }
        return fd
    }

    func close(_ fd: Int32) {
        _ = Darwin.close(fd)
    }

    func identity(parentFD: Int32, name: String) throws -> FileIdentity {
        let status = try stat(parentFD: parentFD, name: name)
        return Self.identity(from: status)
    }

    func entryFacts(parentFD: Int32, name: String) throws -> SecureDeletionEntryFacts {
        let status = try stat(parentFD: parentFD, name: name)
        let identity = Self.identity(from: status)
        let allocated = identity.kind == .regularFile
            ? max(0, Int64(status.st_blocks)) * 512
            : 0
        return SecureDeletionEntryFacts(
            identity: identity,
            linkCount: UInt64(status.st_nlink),
            allocatedBytes: allocated
        )
    }

    func identity(directoryFD: Int32) throws -> FileIdentity {
        var status = Darwin.stat()
        guard fstat(directoryFD, &status) == 0 else {
            throw Self.error(operation: "fstat", path: "fd:\(directoryFD)")
        }
        return Self.identity(from: status)
    }

    func fingerprint(parentFD: Int32, name: String) throws -> DeletionContentFingerprint {
        let status = try stat(parentFD: parentFD, name: name)
        return DeletionContentFingerprint(
            modificationNanoseconds: Int64(status.st_mtimespec.tv_sec) * 1_000_000_000
                + Int64(status.st_mtimespec.tv_nsec),
            logicalSize: Int64(status.st_size)
        )
    }

    func createDirectory(parentFD: Int32, name: String, mode: mode_t) throws {
        guard mkdirat(parentFD, name, mode) == 0 else {
            throw Self.error(operation: "mkdirat", path: name)
        }
    }

    func createRegularFile(parentFD: Int32, name: String, contents: Data) throws {
        let fd = openat(
            parentFD,
            name,
            O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY | O_CLOEXEC,
            mode_t(0o600)
        )
        guard fd >= 0 else {
            throw Self.error(operation: "openat", path: name)
        }
        defer { close(fd) }
        try contents.withUnsafeBytes { raw in
            guard let baseAddress = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let wrote = Darwin.write(fd, baseAddress.advanced(by: offset), raw.count - offset)
                guard wrote > 0 else {
                    throw Self.error(operation: "write", path: name)
                }
                offset += wrote
            }
        }
    }

    func openDirectory(parentFD: Int32, name: String) throws -> Int32 {
        let fd = openat(parentFD, name, directoryOpenFlags)
        guard fd >= 0 else {
            throw Self.error(operation: "openat", path: name)
        }
        return fd
    }

    func openEntry(parentFD: Int32, name: String, kind: FileObjectKind) throws -> Int32 {
        let flags = kind == .symbolicLink
            ? O_SYMLINK | O_CLOEXEC
            : O_EVTONLY | O_CLOEXEC | O_NOFOLLOW
        let fd = openat(parentFD, name, flags)
        guard fd >= 0 else {
            throw Self.error(operation: "openat", path: name)
        }
        return fd
    }

    func linkCount(fd: Int32) throws -> UInt64 {
        UInt64(try status(fd: fd).st_nlink)
    }

    func allocatedBytes(fd: Int32) throws -> Int64 {
        max(0, Int64(try status(fd: fd).st_blocks)) * 512
    }

    private func status(fd: Int32) throws -> Darwin.stat {
        var status = Darwin.stat()
        guard fstat(fd, &status) == 0 else {
            throw Self.error(operation: "fstat", path: "fd:\(fd)")
        }
        return status
    }

    func rename(
        fromParentFD: Int32,
        fromName: String,
        toParentFD: Int32,
        toName: String
    ) throws {
        guard renameatx_np(
            fromParentFD,
            fromName,
            toParentFD,
            toName,
            UInt32(RENAME_EXCL)
        ) == 0 else {
            throw Self.error(
                operation: "renameatx_np",
                path: "\(fromName) -> \(toName)"
            )
        }
    }

    func unlink(parentFD: Int32, name: String, removeDirectory: Bool) throws {
        let flags = removeDirectory ? AT_REMOVEDIR : 0
        guard unlinkat(parentFD, name, flags) == 0 else {
            throw Self.error(operation: "unlinkat", path: name)
        }
    }

    func childNames(directoryFD: Int32) throws -> [String] {
        let duplicateFD = dup(directoryFD)
        guard duplicateFD >= 0 else {
            throw Self.error(operation: "dup", path: "fd:\(directoryFD)")
        }
        guard lseek(duplicateFD, 0, SEEK_SET) != -1 else {
            let capturedError = errno
            _ = Darwin.close(duplicateFD)
            throw SecureDeletionFileSystemError(
                operation: "lseek",
                path: "fd:\(directoryFD)",
                code: capturedError
            )
        }
        guard let directory = fdopendir(duplicateFD) else {
            let capturedError = errno
            _ = Darwin.close(duplicateFD)
            throw SecureDeletionFileSystemError(
                operation: "fdopendir",
                path: "fd:\(directoryFD)",
                code: capturedError
            )
        }
        defer { closedir(directory) }

        var names: [String] = []
        errno = 0
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." {
                names.append(name)
            }
            errno = 0
        }
        guard errno == 0 else {
            throw Self.error(operation: "readdir", path: "fd:\(directoryFD)")
        }
        return names.sorted()
    }

    /// 根对象已经隔离之后的子树删除。不排序、不改名，直接 `fstatat` + `unlinkat`。
    func removeTreeContents(directoryFD: Int32) throws -> Int64 {
        let names = try listedNames(directoryFD: directoryFD)
        var freed: Int64 = 0
        for name in names {
            freed += try removeListedEntry(directoryFD: directoryFD, name: name)
        }
        return freed
    }

    private func listedNames(directoryFD: Int32) throws -> [String] {
        let duplicateFD = dup(directoryFD)
        guard duplicateFD >= 0 else {
            throw Self.error(operation: "dup", path: "fd:\(directoryFD)")
        }
        guard lseek(duplicateFD, 0, SEEK_SET) != -1 else {
            let capturedError = errno
            _ = Darwin.close(duplicateFD)
            throw SecureDeletionFileSystemError(
                operation: "lseek",
                path: "fd:\(directoryFD)",
                code: capturedError
            )
        }
        guard let directory = fdopendir(duplicateFD) else {
            let capturedError = errno
            _ = Darwin.close(duplicateFD)
            throw SecureDeletionFileSystemError(
                operation: "fdopendir",
                path: "fd:\(directoryFD)",
                code: capturedError
            )
        }
        defer { closedir(directory) }

        var names: [String] = []
        errno = 0
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." {
                names.append(name)
            }
            errno = 0
        }
        guard errno == 0 else {
            throw Self.error(operation: "readdir", path: "fd:\(directoryFD)")
        }
        return names
    }

    private func removeListedEntry(directoryFD: Int32, name: String) throws -> Int64 {
        let status = try stat(parentFD: directoryFD, name: name)
        let entryKind = Self.kind(for: status.st_mode)
        if entryKind == .directory {
            let childFD = try openDirectory(parentFD: directoryFD, name: name)
            defer { close(childFD) }
            let nested = try removeTreeContents(directoryFD: childFD)
            try unlink(parentFD: directoryFD, name: name, removeDirectory: true)
            return nested + max(0, Int64(status.st_blocks)) * 512
        }
        let bytes = entryKind == .regularFile && status.st_nlink == 1
            ? max(0, Int64(status.st_blocks)) * 512
            : 0
        try unlink(parentFD: directoryFD, name: name, removeDirectory: false)
        return bytes
    }

    private func stat(parentFD: Int32, name: String) throws -> Darwin.stat {
        var status = Darwin.stat()
        guard fstatat(parentFD, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw Self.error(operation: "fstatat", path: name)
        }
        return status
    }

    private static func kind(for mode: mode_t) -> FileObjectKind {
        switch mode & S_IFMT {
        case S_IFREG: return .regularFile
        case S_IFDIR: return .directory
        case S_IFLNK: return .symbolicLink
        default: return .other
        }
    }

    private static func identity(from status: Darwin.stat) -> FileIdentity {
        FileIdentity(
            device: UInt64(status.st_dev),
            inode: UInt64(status.st_ino),
            kind: kind(for: status.st_mode)
        )
    }

    private static func error(operation: String, path: String) -> SecureDeletionFileSystemError {
        SecureDeletionFileSystemError(operation: operation, path: path, code: errno)
    }
}
