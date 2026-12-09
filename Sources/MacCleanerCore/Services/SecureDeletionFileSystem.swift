import Darwin
import Foundation

protocol SecureDeletionFileSystem: Sendable {
    func openDirectory(path: String) throws -> Int32
    func close(_ fd: Int32)
    func identity(parentFD: Int32, name: String) throws -> FileIdentity
    func identity(directoryFD: Int32) throws -> FileIdentity
    func fingerprint(parentFD: Int32, name: String) throws -> DeletionContentFingerprint
    func createDirectory(parentFD: Int32, name: String, mode: mode_t) throws
    /// 在已绑定的目录 fd 下排他创建普通文件并写完内容。不跟随链接。
    func createRegularFile(parentFD: Int32, name: String, contents: Data) throws
    func openDirectory(parentFD: Int32, name: String) throws -> Int32
    func openEntry(parentFD: Int32, name: String, kind: FileObjectKind) throws -> Int32
    func linkCount(fd: Int32) throws -> UInt64
    /// 该描述符当前占用的已分配字节（`st_blocks * 512`）。负块数按 0。
    func allocatedBytes(fd: Int32) throws -> Int64
    /// Atomically renames only when the destination does not exist.
    func rename(
        fromParentFD: Int32,
        fromName: String,
        toParentFD: Int32,
        toName: String
    ) throws
    func unlink(parentFD: Int32, name: String, removeDirectory: Bool) throws
    func childNames(directoryFD: Int32) throws -> [String]
}

struct SecureDeletionFileSystemError: Error, Equatable, Sendable, CustomStringConvertible {
    let operation: String
    let path: String
    let code: Int32

    var description: String {
        "\(operation) failed for \(path) (errno=\(code): \(String(cString: strerror(code))))"
    }
}
