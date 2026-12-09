import Darwin
import Foundation
import Testing
@testable import MacCleanerCore

@Suite("永久删除基准", .serialized)
struct SecureDeletionBenchmarkTests {
    @Test(
        "五万个小文件：现有执行器与 FileManager.removeItem",
        .enabled(if: ProcessInfo.processInfo.environment["MAC_CLEANER_BENCH"] == "1")
    )
    func fiftyThousandFiles() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("secure-deletion-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let executorTree = root.appendingPathComponent("executor", isDirectory: true)
        let foundationTree = root.appendingPathComponent("foundation", isDirectory: true)
        try FileManager.default.createDirectory(at: executorTree, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: foundationTree, withIntermediateDirectories: false)
        let payload = root.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false)
        try writeSmallFiles(count: 50_000, in: payload)
        try FileManager.default.copyItem(at: payload, to: executorTree.appendingPathComponent("tree"))
        try FileManager.default.copyItem(at: payload, to: foundationTree.appendingPathComponent("tree"))

        let executorTarget = executorTree.appendingPathComponent("tree")
        let foundationTarget = foundationTree.appendingPathComponent("tree")
        let snapshot = try deletionSnapshot(of: executorTarget)

        let executorStarted = ContinuousClock.now
        let result = SecureDeletionExecutor().execute(
            target: snapshot.target,
            expectedSize: 0,
            expectedFingerprint: snapshot.fingerprint,
            mode: .permanent
        )
        let executorElapsed = ContinuousClock.now - executorStarted

        let foundationStarted = ContinuousClock.now
        try FileManager.default.removeItem(at: foundationTarget)
        let foundationElapsed = ContinuousClock.now - foundationStarted

        let executorSeconds = seconds(executorElapsed)
        let foundationSeconds = seconds(foundationElapsed)
        let ratio = foundationSeconds == 0 ? 0 : executorSeconds / foundationSeconds

        guard case .cleaned = result else {
            Issue.record("执行器删除失败")
            return
        }
        #expect(!FileManager.default.fileExists(atPath: executorTarget.path))
        #expect(!FileManager.default.fileExists(atPath: foundationTarget.path))
        #expect(ratio <= 2)
    }

    private func writeSmallFiles(count: Int, in directory: URL) throws {
        let parent = try openDirectory(directory.path)
        defer { _ = Darwin.close(parent) }
        let contents = Data("x".utf8)
        try contents.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            for index in 0..<count {
                let name = String(format: "f%05d", index)
                let fd = name.withCString {
                    Darwin.openat(parent, $0, O_CREAT | O_WRONLY | O_EXCL | O_CLOEXEC, 0o600)
                }
                guard fd >= 0 else {
                    throw POSIXError(.EIO)
                }
                let written = Darwin.write(fd, base, buffer.count)
                _ = Darwin.close(fd)
                guard written == buffer.count else {
                    throw POSIXError(.EIO)
                }
            }
        }
    }

    private func openDirectory(_ path: String) throws -> Int32 {
        let fd = path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard fd >= 0 else { throw POSIXError(.EIO) }
        return fd
    }

    private func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}

private struct BenchDeletionSnapshot {
    let target: DeletionGuard.ValidatedTarget
    let fingerprint: DeletionContentFingerprint
}

private func deletionSnapshot(of url: URL) throws -> BenchDeletionSnapshot {
    let fileSystem = POSIXSecureDeletionFileSystem()
    let parent = url.deletingLastPathComponent()
    let parentFD = try fileSystem.openDirectory(path: parent.path)
    defer { fileSystem.close(parentFD) }
    let identity = try fileSystem.identity(parentFD: parentFD, name: url.lastPathComponent)
    return BenchDeletionSnapshot(
        target: DeletionGuard.ValidatedTarget(
            identity: identity,
            canonicalParentPath: parent.path,
            finalComponent: url.lastPathComponent,
            canonicalPath: url.path
        ),
        fingerprint: try fileSystem.fingerprint(parentFD: parentFD, name: url.lastPathComponent)
    )
}
