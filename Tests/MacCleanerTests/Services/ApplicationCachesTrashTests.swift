import Foundation
import Testing
@testable import MacCleanerCore

/// ApplicationCachesModule 的清理必须走废纸篓：应用缓存（含第三方通讯
/// 应用）可能含用户数据，永久删除不可恢复。
///
/// 该模块的 clean 内部使用生产 DeletionPolicyCatalog（真实 home），
/// 因此本测试在真实 ~/Library/Caches 下创建一个唯一命名的临时目录，
/// 清理后验证它进入了废纸篓而非被永久删除；测试结束清理废纸篓中
/// 由本测试创建的条目。
@Suite("ApplicationCaches 删除策略")
struct ApplicationCachesTrashTests {
    @Test("应用缓存扫描使用共享目录测量")
    func scanUsesSharedDirectoryMeasurement() async throws {
        let home = try TemporaryHome.fixture(files: [
            "Library/Caches/com.example.fixture/cache.bin": "small-on-disk-fixture",
            "Library/Caches/com.apple.huge/ignored.bin": "must-not-be-traversed",
        ])
        defer { home.remove() }

        let cachePath = home.path("Library/Caches/com.example.fixture")
        let applePath = home.path("Library/Caches/com.apple.huge")
        let snapshotSize: Int64 = 64 * 1024 * 1024
        let fallback = ApplicationCachesFallbackRecorder()
        let store = TraversalSnapshotStore(
            roots: [home.path("Library/Caches")],
            builder: ApplicationCachesSnapshotBuilder(
                root: home.path("Library/Caches"),
                measurements: [
                    cachePath: DirectorySizeMeasurement(
                        allocatedBytes: snapshotSize,
                        entryCount: 1,
                        completed: true
                    ),
                    applePath: DirectorySizeMeasurement(
                        allocatedBytes: 1_024,
                        entryCount: 1,
                        completed: true
                    ),
                ]
            ),
            fallback: fallback
        )

        let module = ApplicationCachesModule(homeDirectory: home.url)
        let result = try await module.scan(context: ScanContext(traversalStore: store))

        #expect(module.directorySizeRoots == [home.path("Library/Caches")])
        #expect(result.items.first { $0.path == cachePath }?.size == snapshotSize)
        #expect(result.items.first { $0.path == applePath }?.evidenceTags.contains("system-managed") == true)
        #expect(await fallback.requestedPaths.isEmpty)
    }

    @Test("应用缓存清理使用废纸篓（可恢复），不做永久删除")
    func cleanUsesTrash() async throws {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        let dirName = "devclean-trash-policy-test-\(UUID().uuidString)"
        let dir = "\(home)/Library/Caches/\(dirName)"
        let trashEntry = "\(home)/.Trash/\(dirName)"

        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let payload = (dir as NSString).appendingPathComponent("payload.bin")
        fm.createFile(atPath: payload, contents: Data(count: 256))

        // 无论断言成败，本测试创建的目录都不能残留：
        // 还在 Caches 里就直接删，进了废纸篓就从废纸篓删（仅限本测试创建的唯一名）。
        defer {
            if fm.fileExists(atPath: dir) { try? fm.removeItem(atPath: dir) }
            if fm.fileExists(atPath: trashEntry) { try? fm.removeItem(atPath: trashEntry) }
        }

        let provider = POSIXFileIdentityProvider()
        let item = CleanableItem(
            path: dir,
            displayName: "Trash Policy Test",
            size: 256,
            category: .applicationCaches,
            fileIdentity: try provider.identity(at: dir)
        )

        let report = try await ApplicationCachesModule().clean(items: [item], dryRun: false)

        #expect(report.failureCount == 0)
        #expect(report.successCount == 1)
        #expect(report.deletedItems.first?.movedToTrash == true, "应用缓存必须移到废纸篓而非永久删除")
        #expect(!fm.fileExists(atPath: dir))
    }
}

private actor ApplicationCachesSnapshotBuilder: TraversalSnapshotBuilding {
    let root: String
    let measurements: [String: DirectorySizeMeasurement]

    init(root: String, measurements: [String: DirectorySizeMeasurement]) {
        self.root = root
        self.measurements = measurements
    }

    func build(root: String) async throws -> TraversalSnapshot {
        #expect(root == self.root)
        return TraversalSnapshot(
            root: root,
            directories: measurements,
            identities: [:],
            visitedEntryCount: measurements.count
        )
    }
}

private actor ApplicationCachesFallbackRecorder: DirectorySizeMeasuring {
    private(set) var requestedPaths: [String] = []

    func directorySizeAsync(at path: String) async -> Int64 {
        requestedPaths.append(path)
        return 0
    }
}
