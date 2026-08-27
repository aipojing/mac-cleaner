import Foundation
import Testing
@testable import MacCleanerCore

/// ApplicationCachesModule 的清理必须走废纸篓：应用缓存（含第三方通讯
/// 应用）可能含用户数据，永久删除不可恢复。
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
        let dirName = "trash-policy-\(UUID().uuidString)"
        let home = try TemporaryHome.fixture(files: [
            "Library/Caches/\(dirName)/payload.bin": String(repeating: "x", count: 256),
        ])
        defer { home.remove() }
        let dir = home.path("Library/Caches/\(dirName)")
        let executor = RecordingSecureDeletionExecutor()
        let deleter = Deleter(
            policyCatalog: TestDeletionPolicyCatalog(
                allowedRoots: [home.path("Library/Caches")]
            ),
            executor: executor
        )

        let provider = POSIXFileIdentityProvider()
        let item = CleanableItem(
            path: dir,
            displayName: "Trash Policy Test",
            size: 256,
            category: .applicationCaches,
            fileIdentity: try provider.identity(at: dir)
        )

        let module = ApplicationCachesModule(homeDirectory: home.url, deleter: deleter)
        let report = try await module.clean(items: [item], dryRun: false)

        #expect(report.failureCount == 0)
        #expect(report.successCount == 1)
        #expect(report.deletedItems.first?.movedToTrash == true, "应用缓存必须移到废纸篓而非永久删除")
        let invocation = try #require(executor.invocations.first)
        #expect(executor.invocations.count == 1)
        let canonicalDir = (try provider.canonicalParent(of: dir) as NSString)
            .appendingPathComponent((dir as NSString).lastPathComponent)
        #expect(invocation.target.canonicalPath == canonicalDir)
        #expect(invocation.expectedSize == 256)
        if case .trash = invocation.mode {
            // expected
        } else {
            Issue.record("应用缓存必须使用 trash mode")
        }
        #expect(FileManager.default.fileExists(atPath: dir), "fake executor 不得修改测试 fixture")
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
