import Foundation
import Testing
@testable import MacCleanerCore

final class RootOpenLog: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []

    func add(_ path: String) {
        lock.lock()
        paths.append(path)
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return paths
    }
}

@Suite("共用主目录遍历")
struct SharedHomeTraversalTests {
    @Test("同根同时扫描时扫描根只打开一次，条目与各自遍历相同")
    func sharedWalkOpensTheRootOnceAndMatchesSeparateScans() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeCargoProject("proj", targetBytes: 128 * 1024)
        try fx.write("keep/big.bin", bytes: 8 * 1024)
        try fx.write("Library/secret.bin", bytes: 8 * 1024)
        try fx.write("docs/Library/kept.bin", bytes: 8 * 1024)
        try fx.write(".git/objects/pack/huge.pack", bytes: 8 * 1024)

        let artifacts = fx.module()
        let larges = LargeFileScannerModule(
            scanRoot: fx.root,
            minAllocatedSize: 1024,
            limit: 20,
            homeDirectory: fx.root
        )
        let separateArtifacts = try await artifacts.scan(context: ScanContext())
        let separateLarges = try await larges.scan(context: ScanContext())

        // 直接比较模块扫描结果。协调器收尾时的跨模块合并会把 /private/var
        // 收成 /var，那一步与这次共用遍历无关，两边都走就会把路径拼写差混进来。
        let log = RootOpenLog()
        let executor = FileTraversalExecutor(maxConcurrentJobs: 1, rootOpened: { log.add($0) })
        let sharedContext = ScanContext()
        try await SharedWalkPlanner.fill(
            sharedContext.sharedWalks,
            modules: [artifacts, larges],
            executor: executor,
            onLargeFileUpdate: nil
        )
        let sharedArtifacts = try await artifacts.scan(context: sharedContext)
        let sharedLarges = try await larges.scan(context: sharedContext)

        #expect(Set(sharedArtifacts.items.map(\.path)) == Set(separateArtifacts.items.map(\.path)))
        #expect(pathsAndSizes(sharedArtifacts) == pathsAndSizes(separateArtifacts))
        #expect(pathsAndSizes(sharedLarges) == pathsAndSizes(separateLarges))
        #expect(log.snapshot().filter { $0 == fx.root }.count == 1)
        #expect(sharedLarges.items.contains { $0.path == fx.path("docs/Library/kept.bin") })
        #expect(!sharedLarges.items.contains { $0.path == fx.path("Library/secret.bin") })
        #expect(!sharedLarges.items.contains { $0.path.hasPrefix(fx.path("proj/target/")) })
        #expect(!sharedLarges.items.contains { $0.path.hasPrefix(fx.path(".git/")) })
    }

    @Test("扫描根不同时各自打开自己的根")
    func differentRootsStaySeparate() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeCargoProject("proj", targetBytes: 128 * 1024)
        try fx.mkdir("elsewhere")
        try fx.write("elsewhere/big.bin", bytes: 8 * 1024)

        let log = RootOpenLog()
        let executor = FileTraversalExecutor(maxConcurrentJobs: 1, rootOpened: { log.add($0) })
        let artifacts = ProjectArtifactsModule(
            homeDirectory: URL(fileURLWithPath: fx.root),
            rootOverrides: [fx.root],
            minimumArtifactSize: ProjectArtifactsFixture.smallArtifactThreshold,
            minimumIncrementalSize: ProjectArtifactsFixture.smallIncrementalThreshold,
            traversalExecutor: executor
        )
        let larges = LargeFileScannerModule(
            scanRoot: fx.path("elsewhere"),
            minAllocatedSize: 1024,
            limit: 10,
            homeDirectory: fx.root,
            traversalExecutor: executor
        )
        let coordinator = ScanCoordinator(
            modules: [artifacts, larges],
            traversalExecutor: executor
        )
        _ = try await coordinator.scan()
        let opened = log.snapshot()
        #expect(opened.filter { $0 == fx.root }.count == 1)
        #expect(opened.filter { $0 == fx.path("elsewhere") }.count == 1)
    }

    private func pathsAndSizes(_ result: ScanResult) -> [String: Int64] {
        Dictionary(result.items.map { ($0.path, $0.size) }, uniquingKeysWith: { first, _ in first })
    }
}
