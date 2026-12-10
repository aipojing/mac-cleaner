import Darwin
import Foundation
import Testing
@testable import MacCleanerCore

@Suite("Measured freed bytes")
struct MeasuredFreedTests {
    @Test("目录内外各有一个硬链接时，实际释放不包含该文件")
    func hardLinkOutsideDirectoryIsExcluded() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let outside = (root as NSString).appendingPathComponent("outside.bin")
        let target = (root as NSString).appendingPathComponent("target")
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
        try writeBytes(outside, count: 80_000)
        let inside = (target as NSString).appendingPathComponent("inside.bin")
        #expect(link(outside, inside) == 0)
        try writeBytes((target as NSString).appendingPathComponent("unique.bin"), count: 80_000)

        let linkedBytes = try allocatedBytes(at: outside)
        let expected = try measuredRelease(at: target)
        #expect(linkedBytes > 0)
        #expect(expected + linkedBytes > expected)

        let report = try deleteDirectory(target, scanSize: expected)
        #expect(report.failedItems.isEmpty)
        #expect(report.actualFreed == expected)
        #expect(FileManager.default.fileExists(atPath: outside))
        #expect(try allocatedBytes(at: outside) == linkedBytes)
    }

    @Test("扫描后追加的数据按删除时的已分配大小计入实际释放")
    func appendedBytesUseDeleteTimeAllocation() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let target = (root as NSString).appendingPathComponent("target")
        let file = (target as NSString).appendingPathComponent("data.bin")
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
        try writeBytes(file, count: 100)
        let scanSize = try measuredRelease(at: target)

        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: file))
        try handle.seekToEnd()
        handle.write(Data(repeating: 0xAB, count: 200_000))
        try handle.close()
        let deleteTime = try measuredRelease(at: target)
        #expect(deleteTime > scanSize)

        let report = try deleteDirectory(target, scanSize: scanSize)
        #expect(report.failedItems.isEmpty)
        #expect(report.actualFreed == deleteTime)
        #expect(report.actualFreed != scanSize)
        #expect(!report.freedIsEstimated)
    }

    @Test("无法测量的永久删除保持原数字并标注预估，docker prune 除外")
    func unmeasuredPermanentRemovalIsEstimated() {
        let estimated = CleanupReport(
            module: .iosSimulators,
            deletedItems: [.permanentlyRemoved(
                path: "device:UDID",
                expectedSize: 100,
                verified: true
            )]
        )
        let measured = CleanupReport(
            module: .developerCaches,
            deletedItems: [.permanentlyRemoved(
                path: "/removed",
                expectedSize: 50,
                verified: true,
                measuredFreed: 4096
            )]
        )
        let pruned = CleanupReport(
            module: .docker,
            deletedItems: [.runtimePruned(
                path: "docker-context:default/image-prune",
                expectedSize: 10,
                reclaimedBytes: 8
            )]
        )

        #expect(estimated.actualFreed == 100)
        #expect(estimated.freedIsEstimated)
        #expect(measured.actualFreed == 4096)
        #expect(!measured.freedIsEstimated)
        #expect(pruned.actualFreed == 8)
        #expect(!pruned.freedIsEstimated)

        let estimatedLines = CleanupCLIPresentation.lines(
            for: CleanupRunFacts(reports: [estimated], dryRun: false)
        ) { "\($0) B" }
        let measuredLines = CleanupCLIPresentation.lines(
            for: CleanupRunFacts(reports: [measured], dryRun: false)
        ) { "\($0) B" }
        #expect(estimatedLines.first == "实际释放（预估）: 100 B")
        #expect(measuredLines.first == "实际释放: 4096 B")
    }

    @Test("确认页与报告页使用同一口径说明")
    func confirmationAndReportShareAccountingNote() {
        let message = CleanupAccountingCopy.confirmationMessage(count: 2, sizeText: "1 KB")
        #expect(message.contains(CleanupAccountingCopy.reclaimEstimateLabel))
        #expect(message.contains(CleanupAccountingCopy.basisNote))
        #expect(CleanupAccountingCopy.primaryLabel(dryRun: false, freedIsEstimated: true)
            == "实际释放（预估）")
        #expect(CleanupAccountingCopy.primaryLabel(dryRun: false, freedIsEstimated: false)
            == "实际释放")
        #expect(CleanupAccountingCopy.primaryLabel(dryRun: true, freedIsEstimated: false)
            == "预计可处理")
    }

    private func deleteDirectory(_ path: String, scanSize: Int64) throws -> CleanupReport {
        let item = CleanableItem(
            path: path,
            displayName: "target",
            size: scanSize,
            category: .developerCaches
        ).recordingIdentity(via: POSIXFileIdentityProvider())
        let parent = (path as NSString).deletingLastPathComponent
        return Deleter(policyCatalog: TestDeletionPolicyCatalog(allowedRoots: [parent])).delete(
            items: [item],
            module: .developerCaches,
            dryRun: false,
            useTrash: false
        )
    }

    private func makeRoot() throws -> String {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mc-measured-\(UUID().uuidString)", isDirectory: true)
            .path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        return root
    }

    private func writeBytes(_ path: String, count: Int) throws {
        let data = Data(repeating: 0xAB, count: count)
        #expect(FileManager.default.createFile(atPath: path, contents: data))
    }

    /// 与执行器同一口径：只计 nlink == 1 的普通文件和目录自身的已分配块。
    private func measuredRelease(at path: String) throws -> Int64 {
        let status = try status(at: path)
        let kind = status.st_mode & S_IFMT
        if kind == S_IFLNK { return 0 }
        if kind == S_IFREG {
            return status.st_nlink == 1 ? blocks(status) : 0
        }
        guard kind == S_IFDIR else { return 0 }
        var total = blocks(status)
        for name in try FileManager.default.contentsOfDirectory(atPath: path) {
            total += try measuredRelease(at: (path as NSString).appendingPathComponent(name))
        }
        return total
    }

    private func allocatedBytes(at path: String) throws -> Int64 {
        blocks(try status(at: path))
    }

    private func status(at path: String) throws -> stat {
        var status = Darwin.stat()
        guard lstat(path, &status) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return status
    }

    private func blocks(_ status: stat) -> Int64 {
        max(0, Int64(status.st_blocks)) * 512
    }
}
