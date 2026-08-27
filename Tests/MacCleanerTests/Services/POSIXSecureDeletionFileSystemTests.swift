import Darwin
import Foundation
import Testing
@testable import MacCleanerCore

@Suite("POSIX secure deletion filesystem")
struct POSIXSecureDeletionFileSystemTests {
    private let fileSystem = POSIXSecureDeletionFileSystem()

    @Test("fd-relative identity and fingerprint do not follow symlinks")
    func metadataDoesNotFollowSymlinks() throws {
        try withFixture { root in
            let target = root.appendingPathComponent("target")
            #expect(FileManager.default.createFile(
                atPath: target.path,
                contents: Data("outside".utf8)
            ))
            let link = root.appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(
                atPath: link.path,
                withDestinationPath: target.path
            )

            let parentFD = try fileSystem.openDirectory(path: root.path)
            defer { fileSystem.close(parentFD) }

            let identity = try fileSystem.identity(parentFD: parentFD, name: "link")
            let fingerprint = try fileSystem.fingerprint(parentFD: parentFD, name: "link")
            #expect(identity.kind == .symbolicLink)
            #expect(fingerprint.logicalSize == Int64(target.path.utf8.count))
            #expect(throws: SecureDeletionFileSystemError.self) {
                _ = try fileSystem.openDirectory(parentFD: parentFD, name: "link")
            }
        }
    }

    @Test("created stage has exact 0700 permissions and child enumeration preserves owner fd")
    func stageModeAndChildFDLifetime() throws {
        try withFixture { root in
            let parentFD = try fileSystem.openDirectory(path: root.path)
            defer { fileSystem.close(parentFD) }
            try fileSystem.createDirectory(parentFD: parentFD, name: "stage", mode: 0o700)

            var status = stat()
            #expect(fstatat(parentFD, "stage", &status, AT_SYMLINK_NOFOLLOW) == 0)
            #expect(status.st_mode & mode_t(0o777) == mode_t(0o700))

            let stageFD = try fileSystem.openDirectory(parentFD: parentFD, name: "stage")
            defer { fileSystem.close(stageFD) }
            #expect(FileManager.default.createFile(
                atPath: root.appendingPathComponent("stage/item").path,
                contents: Data()
            ))

            #expect(try fileSystem.childNames(directoryFD: stageFD) == ["item"])
            #expect(fcntl(stageFD, F_GETFD) != -1)
            #expect(try fileSystem.childNames(directoryFD: stageFD) == ["item"])
        }
    }

    @Test("exclusive rename never replaces an existing destination")
    func exclusiveRenamePreservesPlaceholder() throws {
        try withFixture { root in
            let source = root.appendingPathComponent("source")
            let destination = root.appendingPathComponent("destination")
            #expect(FileManager.default.createFile(
                atPath: source.path,
                contents: Data("original".utf8)
            ))
            #expect(FileManager.default.createFile(
                atPath: destination.path,
                contents: Data("placeholder".utf8)
            ))
            let parentFD = try fileSystem.openDirectory(path: root.path)
            defer { fileSystem.close(parentFD) }

            do {
                try fileSystem.rename(
                    fromParentFD: parentFD,
                    fromName: "source",
                    toParentFD: parentFD,
                    toName: "destination"
                )
                Issue.record("exclusive rename unexpectedly replaced its destination")
            } catch let error as SecureDeletionFileSystemError {
                #expect(error.operation == "renameatx_np")
                #expect(error.path.contains("source"))
                #expect(error.code == EEXIST)
            }

            #expect(try Data(contentsOf: source) == Data("original".utf8))
            #expect(try Data(contentsOf: destination) == Data("placeholder".utf8))
        }
    }

    @Test("held entry fd exposes the link-count transition after unlink")
    func entryFDVerifiesRemovedLink() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("target")
            #expect(FileManager.default.createFile(atPath: file.path, contents: Data()))
            let parentFD = try fileSystem.openDirectory(path: root.path)
            defer { fileSystem.close(parentFD) }
            let entryFD = try fileSystem.openEntry(
                parentFD: parentFD,
                name: "target",
                kind: .regularFile
            )
            defer { fileSystem.close(entryFD) }

            #expect(try fileSystem.identity(directoryFD: entryFD)
                == fileSystem.identity(parentFD: parentFD, name: "target"))
            let before = try fileSystem.linkCount(fd: entryFD)
            try fileSystem.unlink(parentFD: parentFD, name: "target", removeDirectory: false)
            let after = try fileSystem.linkCount(fd: entryFD)

            #expect(before == after + 1)
            #expect(after == 0)
        }
    }

    @Test("filesystem errors retain operation path and errno")
    func errorContext() throws {
        try withFixture { root in
            let parentFD = try fileSystem.openDirectory(path: root.path)
            defer { fileSystem.close(parentFD) }

            do {
                _ = try fileSystem.identity(parentFD: parentFD, name: "missing")
                Issue.record("missing entry unexpectedly returned identity")
            } catch let error as SecureDeletionFileSystemError {
                #expect(error.operation == "fstatat")
                #expect(error.path == "missing")
                #expect(error.code == ENOENT)
                #expect(error.description.contains("errno=\(ENOENT)"))
            }
        }
    }

    private func withFixture(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("posix-secure-deletion-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }
}
