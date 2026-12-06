import Foundation
import Testing
@testable import MacCleanerCore

/// M3 子扫描错误写入 `ScanResult.issues`（A3.6）。
///
/// 目录无读权限时，共享遍历快照不会抛错，而是返回 `completed == false`
/// 的零值测量；模块必须把这种情况记为问题，而不是静默跳过。
@Suite("子扫描问题记录", .serialized)
struct SubscanIssueTests {
    private struct InjectedFailure: Error {}

    /// 对指定根抛出给定错误，其余根返回空快照。
    private actor FailingSnapshotBuilder: TraversalSnapshotBuilding {
        let failingRoot: String
        let error: any Error

        init(failingRoot: String, error: any Error) {
            self.failingRoot = TraversalRootPlanner.normalized(failingRoot)
            self.error = error
        }

        func build(root: String) async throws -> TraversalSnapshot {
            if TraversalRootPlanner.normalized(root) == failingRoot { throw error }
            return try await TraversalSnapshotBuilder().build(root: root)
        }
    }

    private func withUnreadable<T>(_ path: String, _ body: () async throws -> T) async rethrows -> T {
        chmod(path, 0o000)
        defer { chmod(path, 0o755) }
        return try await body()
    }

    private func developerModule(_ home: TemporaryHome) -> DeveloperCachesModule {
        DeveloperCachesModule(homeDirectory: home.url, homebrewCellarPaths: [], shell: MockShellExecutor())
    }

    // MARK: - DeveloperCachesModule

    @Test("A3.6 测量前提：无读权限的目录得到不完整的零值测量，而不是抛错")
    func unreadableDirectoryYieldsIncompleteMeasurement() async throws {
        let home = try TemporaryHome.fixture(files: [".npm/a.bin": "npm"])
        defer { home.remove() }
        let npm = home.path(".npm")

        let measurement = try await withUnreadable(npm) {
            try await ScanContext(traversalStore: TraversalSnapshotStore(roots: [npm]))
                .directoryMeasurement(at: npm)
        }

        #expect(measurement.completed == false)
        #expect(measurement.allocatedBytes == 0)
    }

    @Test("A3.6 开发者缓存：无读权限目录记一条权限不足，其余子扫描照常返回")
    func developerCachesRecordPermissionDenied() async throws {
        let home = try TemporaryHome.fixture(files: [
            ".npm/a.bin": "npm",
            ".cargo/registry/cache/b.bin": "cargo",
        ])
        defer { home.remove() }
        let module = developerModule(home)
        let npm = home.path(".npm")

        let result = try await withUnreadable(npm) {
            try await module.scan(context: moduleScanContext(for: module))
        }

        #expect(result.issues.map(\.path) == [npm])
        #expect(result.issues.first?.reason == .permissionDenied)
        #expect(result.items.map(\.path) == [home.path(".cargo/registry/cache")])
    }

    @Test("A3.6 开发者缓存：需要列目录的子扫描遇到无读权限目录同样记录")
    func developerCachesRecordUnreadableListing() async throws {
        let home = try TemporaryHome.fixture(files: [
            ".gradle/caches/8.0/a.bin": "gradle",
            ".npm/b.bin": "npm",
        ])
        defer { home.remove() }
        let module = developerModule(home)
        let caches = home.path(".gradle/caches")

        let result = try await withUnreadable(caches) {
            try await module.scan(context: moduleScanContext(for: module))
        }

        #expect(result.issues.map(\.path) == [caches])
        #expect(result.issues.first?.reason == .permissionDenied)
        #expect(result.items.map(\.path) == [home.path(".npm")])
    }

    @Test("A3.6 开发者缓存：子扫描抛出的错误记为读取失败，其余条目照常返回")
    func developerCachesRecordThrownError() async throws {
        let home = try TemporaryHome.fixture(files: [
            ".npm/a.bin": "npm",
            ".cargo/registry/cache/b.bin": "cargo",
        ])
        defer { home.remove() }
        let module = developerModule(home)
        let npm = home.path(".npm")
        let store = TraversalSnapshotStore(
            roots: module.directorySizeRoots,
            builder: FailingSnapshotBuilder(failingRoot: npm, error: InjectedFailure())
        )

        let result = try await module.scan(context: ScanContext(traversalStore: store))

        #expect(result.issues.map(\.path) == [npm])
        #expect(result.issues.first?.reason == .readFailed)
        #expect(result.items.map(\.path) == [home.path(".cargo/registry/cache")])
    }

    @Test("A3.6 开发者缓存：取消仍按取消传播，不产出带问题的残缺结果")
    func developerCachesPropagateCancellation() async throws {
        let home = try TemporaryHome.fixture(files: [".npm/a.bin": "npm"])
        defer { home.remove() }
        let module = developerModule(home)
        let store = TraversalSnapshotStore(
            roots: module.directorySizeRoots,
            builder: FailingSnapshotBuilder(failingRoot: home.path(".npm"), error: CancellationError())
        )

        await #expect(throws: CancellationError.self) {
            _ = try await module.scan(context: ScanContext(traversalStore: store))
        }
    }

    // MARK: - XcodeModule

    @Test("A3.6 Xcode：DerivedData 项目目录无读权限时记一条权限不足，其余条目照常返回")
    func xcodeRecordsPermissionDenied() async throws {
        let home = try TemporaryHome.fixture(files: [
            "Library/Developer/Xcode/DerivedData/App-abc/a.bin": "dd",
            "Library/Developer/Xcode/Archives/2026-12-01/b.bin": "archive",
        ])
        defer { home.remove() }
        let module = XcodeModule(homeDirectory: home.url)
        let project = home.path("Library/Developer/Xcode/DerivedData/App-abc")

        let result = try await withUnreadable(project) {
            try await module.scan(context: moduleScanContext(for: module))
        }

        #expect(result.issues.map(\.path) == [project])
        #expect(result.issues.first?.reason == .permissionDenied)
        #expect(result.items.map(\.path) == [home.path("Library/Developer/Xcode/Archives/2026-12-01")])
    }

    @Test("A3.6 Xcode：DerivedData 目录本身无读权限时记录该目录")
    func xcodeRecordsUnreadableListing() async throws {
        let home = try TemporaryHome.fixture(files: [
            "Library/Developer/Xcode/DerivedData/App-abc/a.bin": "dd",
            "Library/Developer/CoreSimulator/Caches/c.bin": "sim",
        ])
        defer { home.remove() }
        let module = XcodeModule(homeDirectory: home.url)
        let derivedData = home.path("Library/Developer/Xcode/DerivedData")

        let result = try await withUnreadable(derivedData) {
            try await module.scan(context: moduleScanContext(for: module))
        }

        #expect(result.issues.map(\.path) == [derivedData])
        #expect(result.issues.first?.reason == .permissionDenied)
        #expect(result.items.map(\.path) == [home.path("Library/Developer/CoreSimulator/Caches")])
    }

    @Test("A3.6 Xcode：子扫描抛出的错误记为读取失败；取消仍按取消传播")
    func xcodeRecordsThrownErrorAndPropagatesCancellation() async throws {
        let home = try TemporaryHome.fixture(files: [
            "Library/Developer/Xcode/DerivedData/App-abc/a.bin": "dd",
            "Library/Developer/CoreSimulator/Caches/c.bin": "sim",
        ])
        defer { home.remove() }
        let module = XcodeModule(homeDirectory: home.url)
        let project = home.path("Library/Developer/Xcode/DerivedData/App-abc")

        let failing = TraversalSnapshotStore(
            roots: module.directorySizeRoots,
            builder: FailingSnapshotBuilder(failingRoot: project, error: InjectedFailure())
        )
        let result = try await module.scan(context: ScanContext(traversalStore: failing))
        #expect(result.issues.map(\.path) == [project])
        #expect(result.issues.first?.reason == .readFailed)
        #expect(result.items.map(\.path) == [home.path("Library/Developer/CoreSimulator/Caches")])

        let cancelling = TraversalSnapshotStore(
            roots: module.directorySizeRoots,
            builder: FailingSnapshotBuilder(failingRoot: project, error: CancellationError())
        )
        await #expect(throws: CancellationError.self) {
            _ = try await module.scan(context: ScanContext(traversalStore: cancelling))
        }
    }
}
