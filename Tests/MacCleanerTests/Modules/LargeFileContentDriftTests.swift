import Foundation
import Testing
@testable import MacCleanerCore

@Suite("大文件内容漂移")
struct LargeFileContentDriftTests {
    @Test("扫描后原地改写内容仍被拒绝，文件保留")
    func scannedLargeFileRejectsInPlaceRewrite() async throws {
        let home = try TemporaryHome.fixture(files: [
            "notes.bin": String(repeating: "a", count: 8_192),
        ])
        defer { home.remove() }
        let module = LargeFileScannerModule(
            scanRoot: home.path,
            minAllocatedSize: 1,
            homeDirectory: home.path
        )

        let scanned = try await ScanCoordinator(modules: [module]).scan()
        let item = try #require(scanned.first?.items.first { $0.path == home.path("notes.bin") })
        #expect(item.recordedModificationNanoseconds != nil)
        #expect(item.recordedContentSize != nil)
        let inode = try #require(item.fileIdentity?.inode)

        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: item.path))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("changed".utf8))
        try handle.close()
        #expect(try POSIXFileIdentityProvider().identity(at: item.path).inode == inode)

        let report = try await module.clean(items: [item], dryRun: false)

        #expect(report.failureCount == 1)
        #expect(report.failedItems.first?.reason == .contentModified)
        #expect(FileManager.default.fileExists(atPath: item.path))
    }

    @Test("大文件条目指纹缺失时拒绝删除")
    func missingFingerprintIsRefused() throws {
        let home = try TemporaryHome.fixture(files: [
            "notes.bin": String(repeating: "a", count: 64),
        ])
        defer { home.remove() }
        let path = home.path("notes.bin")
        let item = CleanableItem(
            path: path,
            displayName: "notes.bin",
            size: 64,
            category: .largeFiles,
            fileIdentity: try POSIXFileIdentityProvider().identity(at: path)
        )

        let report = Deleter(policyCatalog: DeletionPolicyCatalog(home: home.path))
            .delete(items: [item], module: .largeFiles, dryRun: false, useTrash: true)

        #expect(report.successCount == 0)
        #expect(report.failedItems.first?.error == "扫描后无法确认文件未变化")
        #expect(FileManager.default.fileExists(atPath: path))
    }
}
