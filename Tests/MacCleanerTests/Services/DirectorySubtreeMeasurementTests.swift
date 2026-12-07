import Darwin
import Foundation
import Testing
@testable import MacCleanerCore

/// M4：一次遍历父目录时同时得到后代目录的大小（Rust `target` 与 `incremental`），
/// 消除 M1 报告的 `incremental` 被测量两次的问题。
@Suite("一次遍历测量后代目录", .serialized)
struct DirectorySubtreeMeasurementTests {
    @Test("后代目录大小与单独测量一致，且只启动一次遍历")
    func subtreeSizesMatchSeparateMeasurements() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.write("target/debug/incremental/a.bin", bytes: 9_000)
        try fx.write("target/debug/deps/b.bin", bytes: 20_000)
        try fx.write("target/aarch64-apple-darwin/release/incremental/c.bin", bytes: 5_000)
        try fx.write("target/x/release/incremental/locked.bin", bytes: 7_000)
        // 跨越子目录边界的硬链接：父目录只计一次，子目录各自计入
        #expect(link(fx.path("target/debug/incremental/a.bin"), fx.path("target/debug/deps/a-link.bin")) == 0)
        #expect(link(
            fx.path("target/debug/incremental/a.bin"),
            fx.path("target/aarch64-apple-darwin/release/incremental/a-link.bin")
        ) == 0)
        try fx.mkdir("target/debug/incremental/nested/incremental")
        try fx.write("target/debug/incremental/nested/incremental/d.bin", bytes: 3_000)
        chmod(fx.path("target/x/release/incremental"), 0o000)

        let target = fx.path("target")
        let subtrees: Set<String> = [
            fx.path("target/debug/incremental"),
            fx.path("target/debug/incremental/nested/incremental"),
            fx.path("target/aarch64-apple-darwin/release/incremental"),
            fx.path("target/x/release/incremental"),
            fx.path("target/missing/incremental"),
        ]

        let separateScanner = DiskScanner(executor: FileTraversalExecutor(maxConcurrentJobs: 1))
        var expected: [String: Int64] = [:]
        for path in subtrees {
            expected[path] = await separateScanner.directorySizeAsync(at: path)
        }
        let expectedTotal = await separateScanner.directorySizeAsync(at: target)

        let executor = FileTraversalExecutor(maxConcurrentJobs: 1)
        let combined = await DiskScanner(executor: executor).directorySizesAsync(at: target, including: subtrees)

        #expect(combined.total == expectedTotal)
        #expect(combined.subtrees == expected)
        #expect(expected[fx.path("target/debug/incremental")]! > expected[fx.path("target/debug/incremental/nested/incremental")]!)
        #expect(expected[fx.path("target/x/release/incremental")] == 0)
        #expect(expected[fx.path("target/missing/incremental")] == 0)
        #expect(executor.diagnostics.totalStartedJobs == 1)
    }

    @Test("回退路径：父目录与后代目录只请求一次合并测量")
    func storeFallbackUsesOneCombinedRequest() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.write("target/debug/incremental/a.bin", bytes: 9_000)
        try fx.write("target/debug/deps/b.bin", bytes: 20_000)
        let target = fx.path("target")
        let incremental = fx.path("target/debug/incremental")
        let recorder = SubtreeFallbackRecorder()
        let store = TraversalSnapshotStore(roots: [], builder: TraversalSnapshotBuilder(), fallback: recorder)

        let measured = try await store.measurements(at: target, including: [incremental])

        let scanner = DiskScanner()
        #expect(measured[target]?.allocatedBytes == (await scanner.directorySizeAsync(at: target)))
        #expect(measured[incremental]?.allocatedBytes == (await scanner.directorySizeAsync(at: incremental)))
        // 存储按规范化路径去重与请求（/private/var → /var）
        #expect(await recorder.combinedRequests == [CombinedRequest(
            path: TraversalRootPlanner.normalized(target),
            subtrees: [TraversalRootPlanner.normalized(incremental)]
        )])
        #expect(await recorder.singleRequests.isEmpty)
    }

    @Test("声明根之下：父目录与后代目录都从同一个快照读取")
    func storeSnapshotServesSubtrees() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.write("target/debug/incremental/a.bin", bytes: 9_000)
        let target = fx.path("target")
        let incremental = fx.path("target/debug/incremental")
        let recorder = SubtreeFallbackRecorder()
        let store = TraversalSnapshotStore(roots: [fx.root], builder: TraversalSnapshotBuilder(), fallback: recorder)

        let measured = try await store.measurements(at: target, including: [incremental])

        let snapshot = try await TraversalSnapshotBuilder().build(root: fx.root)
        #expect(measured[target] == snapshot.measurement(at: target))
        #expect(measured[incremental] == snapshot.measurement(at: incremental))
        #expect(await recorder.combinedRequests.isEmpty)
        #expect(await recorder.singleRequests.isEmpty)
    }

    @Test("项目构建产物模块：incremental 不再单独遍历")
    func projectArtifactsMeasureIncrementalWithParent() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeCargoProject("proj")
        try fx.write("proj/target/debug/incremental/a.bin", bytes: 1024 * 1024)
        let target = fx.path("proj/target")
        let incremental = fx.path("proj/target/debug/incremental")
        let recorder = SubtreeFallbackRecorder()
        let store = TraversalSnapshotStore(roots: [], builder: TraversalSnapshotBuilder(), fallback: recorder)

        let result = try await fx.module().scan(context: ScanContext(traversalStore: store))

        #expect(Set(result.items.map(\.path)) == [target, incremental])
        // 存储按规范化路径去重与请求（/private/var → /var）
        #expect(await recorder.combinedRequests == [CombinedRequest(
            path: TraversalRootPlanner.normalized(target),
            subtrees: [TraversalRootPlanner.normalized(incremental)]
        )])
        #expect(await recorder.singleRequests.isEmpty)
    }
}

struct CombinedRequest: Equatable, Sendable {
    let path: String
    let subtrees: Set<String>
}

/// 记录回退测量请求，并用真实 `DiskScanner` 给出结果。
private actor SubtreeFallbackRecorder: DirectorySizeMeasuring {
    private(set) var singleRequests: [String] = []
    private(set) var combinedRequests: [CombinedRequest] = []
    private let scanner = DiskScanner()

    func directorySizeAsync(at path: String) async -> Int64 {
        singleRequests.append(path)
        return await scanner.directorySizeAsync(at: path)
    }

    func directorySizesAsync(at path: String, including subtrees: Set<String>) async -> DirectorySubtreeSizes {
        combinedRequests.append(CombinedRequest(path: path, subtrees: subtrees))
        return await scanner.directorySizesAsync(at: path, including: subtrees)
    }
}
