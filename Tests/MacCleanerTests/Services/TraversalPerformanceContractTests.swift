import Foundation
import Testing
@testable import MacCleanerCore

@Suite("Traversal performance contract", .serialized)
struct TraversalPerformanceContractTests {
    @Test("重叠测量复用两个根且大小保持一致")
    func sharedSnapshotsReduceTraversalEntries() async throws {
        let fixture = try TraversalPerformanceFixture.make()
        defer { fixture.remove() }

        let legacyExecutor = FileTraversalExecutor(maxConcurrentJobs: 2)
        let legacyScanner = DiskScanner(executor: legacyExecutor)
        var legacySizes: [Int64] = []
        for path in fixture.repeatedPaths {
            legacySizes.append(await legacyScanner.directorySizeAsync(at: path))
        }

        let sharedExecutor = FileTraversalExecutor(maxConcurrentJobs: 2)
        let store = TraversalSnapshotStore(
            roots: fixture.roots,
            executor: sharedExecutor
        )
        var sharedSizes: [Int64] = []
        for path in fixture.repeatedPaths {
            sharedSizes.append(try await store.measurement(at: path)?.allocatedBytes ?? 0)
        }

        let legacy = legacyExecutor.diagnostics
        let shared = sharedExecutor.diagnostics
        #expect(legacySizes == sharedSizes)
        #expect(legacy.totalStartedJobs == 16)
        #expect(shared.totalStartedJobs == 2)
        #expect(shared.totalStartedJobs <= legacy.totalStartedJobs / 2)
        #expect(max(legacy.peakConcurrentJobs, shared.peakConcurrentJobs) <= 2)
    }

    @Test("私有执行器取消后只检查自身 drain 状态")
    func isolatedCancellationDrainsExecutor() async throws {
        let gate = TraversalOperationStartGate()
        let executor = FileTraversalExecutor(
            maxConcurrentJobs: 2,
            operationWillStart: { token in gate.waitUntilCancelled(token) }
        )
        let fixture = try TraversalPerformanceFixture.make()
        defer { fixture.remove() }

        let task = Task {
            await DiskScanner(executor: executor).directorySizeAsync(at: fixture.roots[0])
        }
        await gate.waitUntilStarted()
        task.cancel()
        _ = await task.value

        let diagnostics = executor.diagnostics
        #expect(diagnostics.activeJobs == 0)
        #expect(diagnostics.pendingJobs == 0)
    }

    @Test("不同执行器的计数互不污染")
    func executorDiagnosticsAreIsolated() async throws {
        let first = FileTraversalExecutor(maxConcurrentJobs: 1)
        let second = FileTraversalExecutor(maxConcurrentJobs: 1)

        _ = try await first.run { _ in 1 }
        _ = try await second.run { _ in 2 }
        _ = try await second.run { _ in 3 }

        #expect(first.diagnostics.totalStartedJobs == 1)
        #expect(second.diagnostics.totalStartedJobs == 2)
    }
}

final class TraversalOperationStartGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var startedCount = 0

    func waitUntilCancelled(_ token: TraversalCancellationToken) {
        condition.lock()
        startedCount += 1
        condition.broadcast()
        while !token.isCancelled {
            _ = condition.wait(until: Date(timeIntervalSinceNow: 0.01))
        }
        condition.unlock()
    }

    func waitUntilStarted(count: Int = 1) async {
        while condition.withLock({ startedCount }) < count {
            await Task.yield()
        }
    }

}

private struct TraversalPerformanceFixture {
    let root: URL
    let roots: [String]
    let repeatedPaths: [String]

    static func make() throws -> Self {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("traversal-performance-\(UUID().uuidString)", isDirectory: true)
        let caches = root.appendingPathComponent("Caches", isDirectory: true)
        let logs = root.appendingPathComponent("Logs", isDirectory: true)
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try Data(repeating: 0xA, count: 8_192).write(to: caches.appendingPathComponent("cache.bin"))
        try Data(repeating: 0xB, count: 12_288).write(to: logs.appendingPathComponent("log.bin"))

        let roots = [caches.path, logs.path]
        return Self(
            root: root,
            roots: roots,
            repeatedPaths: (0..<8).flatMap { _ in roots }
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}
