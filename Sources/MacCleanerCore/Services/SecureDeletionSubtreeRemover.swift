import Darwin
import Foundation

/// 根对象已经隔离并核对身份之后，子树只通过目录 fd 的 `unlinkat` 删除。
/// 不跟随符号链接，也不再把每个子项改名进 quarantine。
struct SecureDeletionSubtreeRemover {
    let fileSystem: any SecureDeletionFileSystem
    let hooks: SecureDeletionHooks

    func removeChildren(directoryFD: Int32) throws -> Int64 {
        if hooks.afterChildIdentityBeforeIsolation == nil,
           hooks.afterChildDirectoryIdentityBeforeRemoval == nil,
           let posix = fileSystem as? POSIXSecureDeletionFileSystem {
            return try posix.removeTreeContents(directoryFD: directoryFD)
        }
        var freed: Int64 = 0
        for name in try fileSystem.childNames(directoryFD: directoryFD) {
            freed += try removeEntry(parentFD: directoryFD, name: name)
        }
        return freed
    }

    private func removeEntry(parentFD: Int32, name: String) throws -> Int64 {
        let facts = try fileSystem.entryFacts(parentFD: parentFD, name: name)
        if facts.identity.kind == .directory {
            return try removeDirectory(parentFD: parentFD, name: name, facts: facts)
        }
        if hooks.afterChildIdentityBeforeIsolation != nil {
            hooks.afterChildIdentityBeforeIsolation?(name)
            let current = try fileSystem.identity(parentFD: parentFD, name: name)
            guard current == facts.identity else {
                throw SecureDeletionStateError.identityChanged
            }
        }
        let bytes = facts.identity.kind == .regularFile && facts.linkCount == 1
            ? facts.allocatedBytes
            : 0
        try fileSystem.unlink(parentFD: parentFD, name: name, removeDirectory: false)
        return bytes
    }

    private func removeDirectory(
        parentFD: Int32,
        name: String,
        facts: SecureDeletionEntryFacts
    ) throws -> Int64 {
        let directoryFD = try fileSystem.openDirectory(parentFD: parentFD, name: name)
        defer { fileSystem.close(directoryFD) }
        guard try fileSystem.identity(directoryFD: directoryFD) == facts.identity else {
            throw SecureDeletionStateError.identityChanged
        }
        let childFreed = try removeChildren(directoryFD: directoryFD)
        guard try fileSystem.identity(parentFD: parentFD, name: name) == facts.identity else {
            throw SecureDeletionStateError.identityChanged
        }
        hooks.afterChildDirectoryIdentityBeforeRemoval?(name)
        guard try fileSystem.identity(parentFD: parentFD, name: name) == facts.identity else {
            throw SecureDeletionStateError.identityChanged
        }
        let directoryBytes = try fileSystem.allocatedBytes(fd: directoryFD)
        try fileSystem.unlink(parentFD: parentFD, name: name, removeDirectory: true)
        try verifyRemovedDirectory(directoryFD)
        return childFreed + directoryBytes
    }

    private func verifyRemovedDirectory(_ directoryFD: Int32) throws {
        let probe = ".mac-cleaner-delete-probe-" + UUID().uuidString
        do {
            try fileSystem.createDirectory(parentFD: directoryFD, name: probe, mode: 0o700)
            try? fileSystem.unlink(parentFD: directoryFD, name: probe, removeDirectory: true)
            throw SecureDeletionStateError.identityChanged
        } catch let error as SecureDeletionFileSystemError where error.code == ENOENT {
            // 已删除目录的 fd 上再创建会得到 ENOENT。
        }
    }
}
