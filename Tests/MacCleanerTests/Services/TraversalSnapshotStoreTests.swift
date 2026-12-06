import Darwin
import Foundation
import Testing
@testable import MacCleanerCore

@Suite(.serialized)
struct TraversalSnapshotStoreTests {
    @Test func nestedRootsCollapseToSmallestCoveringSet() {
        let roots = TraversalRootPlanner.minimalRoots([
            "/tmp/home/Library/Caches/com.example.app",
            "/tmp/home/Library/Caches/../Caches",
            "/tmp/home/Library/Logs",
            "/tmp/home/Library/Caches",
        ])

        #expect(roots == [
            "/tmp/home/Library/Caches",
            "/tmp/home/Library/Logs",
        ])
    }

    @Test func rootContainmentUsesPathComponentBoundaries() {
        let roots = TraversalRootPlanner.minimalRoots([
            "/tmp/home/Library/Caches",
            "/tmp/home/Library/Caches2/com.example.app",
        ])

        #expect(roots == [
            "/tmp/home/Library/Caches",
            "/tmp/home/Library/Caches2/com.example.app",
        ])
    }

    @Test func concurrentRequestsBuildOneSnapshot() async throws {
        let root = "/tmp/snapshot-root"
        let childA = root + "/A"
        let childB = root + "/B"
        let builder = CountingTraversalSnapshotBuilder(
            snapshot: snapshot(root: root, paths: [childA, childB])
        )
        let store = TraversalSnapshotStore(roots: [root], builder: builder)

        async let first = store.measurement(at: childA)
        async let second = store.measurement(at: childB)
        _ = try await (first, second)

        #expect(await builder.buildCount(for: root) == 1)
    }

    @Test func measurementUsesDeepestCoveringDeclaredRoot() async throws {
        let parent = "/tmp/snapshot-root"
        let nested = parent + "/nested"
        let target = nested + "/target"
        let builder = RootEchoTraversalSnapshotBuilder(target: target)
        let store = TraversalSnapshotStore(roots: [parent, nested], builder: builder)

        let measurement = try await store.measurement(at: target)

        #expect(measurement?.allocatedBytes == Int64(nested.count))
        #expect(await builder.builtRoots == [nested])
    }

    @Test func parentMeasurementEqualsDescendantAllocatedBytes() async throws {
        try await withTemporaryDirectory { root in
            let childA = root.appendingPathComponent("A", isDirectory: true)
            let childB = root.appendingPathComponent("B", isDirectory: true)
            try FileManager.default.createDirectory(at: childA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: childB, withIntermediateDirectories: true)
            try Data(repeating: 0xA, count: 8_192).write(to: childA.appendingPathComponent("a.bin"))
            try Data(repeating: 0xB, count: 12_288).write(to: childB.appendingPathComponent("b.bin"))

            let snapshot = try await TraversalSnapshotBuilder().build(root: root.path)
            let parent = try #require(snapshot.measurement(at: root.path))
            let a = try #require(snapshot.measurement(at: childA.path))
            let b = try #require(snapshot.measurement(at: childB.path))

            #expect(parent.allocatedBytes == a.allocatedBytes + b.allocatedBytes)
            #expect(parent.entryCount == a.entryCount + b.entryCount)
            #expect(parent.completed)
        }
    }

    @Test func hardLinksWithSameDeviceAndInodeCountOnce() async throws {
        try await withTemporaryDirectory { root in
            let original = root.appendingPathComponent("original.bin")
            let hardLink = root.appendingPathComponent("hard-link.bin")
            try Data(repeating: 0xC, count: 16_384).write(to: original)
            #expect(link(original.path, hardLink.path) == 0)

            var metadata = stat()
            #expect(lstat(original.path, &metadata) == 0)
            let expectedBytes = max(0, Int64(metadata.st_blocks)) * 512

            let snapshot = try await TraversalSnapshotBuilder().build(root: root.path)
            let measurement = try #require(snapshot.measurement(at: root.path))

            #expect(measurement.allocatedBytes == expectedBytes)
            #expect(measurement.entryCount == 2)
            // 默认记账模式只记录目录身份（A4.5）；文件身份相等改在 residual 模式下断言。
            #expect(snapshot.identities[original.path] == nil)
            #expect(snapshot.identities[hardLink.path] == nil)
            let residual = try await TraversalSnapshotBuilder(
                objectAccounting: .residualPhysicalObjects
            ).build(root: root.path)
            #expect(residual.measurement(at: root.path)?.allocatedBytes == expectedBytes)
            let originalIdentity = try #require(residual.identities[original.path])
            #expect(originalIdentity == residual.identities[hardLink.path])
        }
    }

    @Test func symbolicLinksAreRecordedWithoutFollowingTargets() async throws {
        try await withTemporaryDirectory { container in
            let root = container.appendingPathComponent("root", isDirectory: true)
            let target = container.appendingPathComponent("outside.bin")
            let symbolicLink = root.appendingPathComponent("outside-link")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data(repeating: 0xD, count: 32_768).write(to: target)
            try FileManager.default.createSymbolicLink(at: symbolicLink, withDestinationURL: target)

            var linkMetadata = stat()
            #expect(lstat(symbolicLink.path, &linkMetadata) == 0)
            let expectedBytes = max(0, Int64(linkMetadata.st_blocks)) * 512

            let snapshot = try await TraversalSnapshotBuilder().build(root: root.path)
            let measurement = try #require(snapshot.measurement(at: root.path))

            #expect(measurement.allocatedBytes == expectedBytes)
            // 默认记账模式只记录目录身份（A4.5）：符号链接与目标都不在 identities 里。
            #expect(snapshot.identities[symbolicLink.path] == nil)
            #expect(snapshot.identities[target.path] == nil)
            // residual 模式仍记录链接本身、不跟随目标，大小按链接本身计。
            let residual = try await TraversalSnapshotBuilder(
                objectAccounting: .residualPhysicalObjects
            ).build(root: root.path)
            #expect(residual.measurement(at: root.path)?.allocatedBytes == expectedBytes)
            #expect(residual.identities[symbolicLink.path]?.kind == .symbolicLink)
            #expect(residual.identities[symbolicLink.path]?.inode == UInt64(linkMetadata.st_ino))
            #expect(residual.identities[target.path] == nil)
        }
    }

    @Test func physicalObjectAccountingIsOptInForResidualDiscoveryOnly() async throws {
        try await withTemporaryDirectory { root in
            let file = root.appendingPathComponent("payload.bin")
            try Data(repeating: 0xE, count: 8_192).write(to: file)

            let ordinary = try await TraversalSnapshotBuilder().build(root: root.path)
            let residual = try await TraversalSnapshotBuilder(
                objectAccounting: .residualPhysicalObjects
            ).build(root: root.path)

            #expect(!ordinary.objectAccountingEnabled)
            #expect(ordinary.objectRecords.isEmpty)
            #expect(residual.objectAccountingEnabled)
            #expect(residual.objectRecords.count == 1)
            #expect(residual.objectRecords.first?.path == file.path)
            var metadata = stat()
            #expect(lstat(file.path, &metadata) == 0)
            #expect(residual.objectRecords.first?.device == UInt64(metadata.st_dev))
            #expect(residual.objectRecords.first?.inode == UInt64(metadata.st_ino))
            // 默认记账模式只记录目录身份（A4.5）；文件身份只在 residual 模式下记录。
            #expect(ordinary.identities[file.path] == nil)
            #expect(ordinary.identities[root.path]?.kind == .directory)
            #expect(residual.identities[file.path]?.inode == UInt64(metadata.st_ino))
        }
    }

    @Test func cancellingQueuedBuilderThrowsWithoutReturningSnapshot() async throws {
        try await withTemporaryDirectory { root in
            let executor = FileTraversalExecutor(maxConcurrentJobs: 1)
            let blockerState = BlockingTraversalState()
            let blocker = Task {
                try await executor.run { cancellation in
                    blockerState.markStarted()
                    while !cancellation.isCancelled && !blockerState.mayFinish {
                        usleep(1_000)
                    }
                }
            }
            while !blockerState.started {
                await Task.yield()
            }

            let build = Task {
                try await TraversalSnapshotBuilder(executor: executor).build(root: root.path)
            }
            while executor.pendingJobCount == 0 {
                await Task.yield()
            }
            build.cancel()

            await #expect(throws: CancellationError.self) {
                _ = try await build.value
            }
            blockerState.allowFinish()
            try await blocker.value
            #expect(executor.activeJobCount == 0)
            #expect(executor.pendingJobCount == 0)
        }
    }

    @Test func failedBuildDoesNotPublishPartialSnapshot() async throws {
        let root = "/tmp/retry-snapshot-root"
        let builder = FailOnceTraversalSnapshotBuilder(
            snapshot: snapshot(root: root, paths: [root])
        )
        let store = TraversalSnapshotStore(roots: [root], builder: builder)

        await #expect(throws: CancellationError.self) {
            _ = try await store.measurement(at: root)
        }
        let measurement = try await store.measurement(at: root)

        #expect(measurement?.completed == true)
        #expect(await builder.buildCount == 2)
    }

    @Test func cancellingStoreRequestCancelsBuildAndDoesNotPublishIt() async throws {
        let root = "/tmp/cancelled-store-root"
        let builder = CancellationAwareTraversalSnapshotBuilder(
            snapshot: snapshot(root: root, paths: [root])
        )
        let store = TraversalSnapshotStore(roots: [root], builder: builder)
        let request = Task {
            try await store.measurement(at: root)
        }
        while await builder.buildCount == 0 {
            await Task.yield()
        }

        request.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await request.value
        }
        _ = try await store.measurement(at: root)
        #expect(await builder.buildCount == 2)
        #expect(await builder.cancellationCount == 1)
    }

    @Test func cancellingAllBuildsCancelsActiveSnapshotTasks() async throws {
        let root = "/tmp/cancel-all-store-root"
        let builder = CancellationAwareTraversalSnapshotBuilder(
            snapshot: snapshot(root: root, paths: [root])
        )
        let store = TraversalSnapshotStore(roots: [root], builder: builder)
        let request = Task {
            try await store.measurement(at: root)
        }
        while await builder.buildCount == 0 {
            await Task.yield()
        }

        await store.cancelAll()

        await #expect(throws: CancellationError.self) {
            _ = try await request.value
        }
        #expect(await builder.cancellationCount == 1)
    }

    @Test func cancellingOneOfTwoSnapshotWaitersDoesNotCancelSharedBuild() async throws {
        let root = "/tmp/shared-cancellation-root"
        let child = root + "/child"
        let builder = GatedTraversalSnapshotBuilder(
            snapshot: TraversalSnapshot(
                root: root,
                directories: [
                    child: DirectorySizeMeasurement(
                        allocatedBytes: 8_192,
                        entryCount: 1,
                        completed: true
                    )
                ],
                identities: [:],
                visitedEntryCount: 1
            )
        )
        let store = TraversalSnapshotStore(roots: [root], builder: builder)
        let cancelledRequest = Task { try await store.measurement(at: child) }
        let survivingRequest = Task { try await store.measurement(at: child) }
        while await builder.buildCount == 0 {
            await Task.yield()
        }
        try await Task.sleep(for: .milliseconds(20))

        cancelledRequest.cancel()
        try await Task.sleep(for: .milliseconds(20))
        await builder.release()

        await #expect(throws: CancellationError.self) {
            _ = try await cancelledRequest.value
        }
        let survivingMeasurement = try #require(try await survivingRequest.value)
        let reusedMeasurement = try #require(try await store.measurement(at: child))

        #expect(survivingMeasurement.allocatedBytes == 8_192)
        #expect(survivingMeasurement.completed)
        #expect(reusedMeasurement == survivingMeasurement)
        #expect(await builder.buildCount == 1)
        #expect(await builder.cancellationCount == 0)
    }

    @Test func concurrentFallbackRequestsAreMergedByPath() async throws {
        let fallback = CountingDirectorySizeMeasurer(size: 4_096)
        let store = TraversalSnapshotStore(
            roots: ["/tmp/declared-root"],
            builder: CountingTraversalSnapshotBuilder(
                snapshot: snapshot(root: "/tmp/declared-root", paths: [])
            ),
            fallback: fallback
        )
        let path = "/tmp/outside-root/item"

        async let first = store.measurement(at: path)
        async let second = store.measurement(at: path)
        let (firstResult, secondResult) = try await (first, second)

        #expect(firstResult?.allocatedBytes == 4_096)
        #expect(secondResult?.allocatedBytes == 4_096)
        #expect(await fallback.measurementCount == 1)
    }

    @Test func cancellingFallbackRequestCancelsItsTraversal() async throws {
        let fallback = CancellationAwareDirectorySizeMeasurer()
        let store = TraversalSnapshotStore(
            roots: [],
            builder: CountingTraversalSnapshotBuilder(
                snapshot: snapshot(root: "/tmp/unused", paths: [])
            ),
            fallback: fallback
        )
        let request = Task {
            try await store.measurement(at: "/tmp/outside-root/item")
        }
        while await fallback.measurementCount == 0 {
            await Task.yield()
        }

        request.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await request.value
        }
        #expect(await fallback.cancellationCount == 1)
    }

    @Test func cancellingAllFallbackRequestsCancelsWaiterAndAllowsFreshRequest() async throws {
        let fallback = GatedDirectorySizeMeasurer(size: 24_576)
        let store = TraversalSnapshotStore(
            roots: [],
            builder: CountingTraversalSnapshotBuilder(
                snapshot: snapshot(root: "/tmp/unused", paths: [])
            ),
            fallback: fallback
        )
        let path = "/tmp/cancel-all-fallback/item"
        let request = Task { try await store.measurement(at: path) }
        while await fallback.measurementCount == 0 {
            await Task.yield()
        }

        await store.cancelAll()
        await fallback.release()

        await #expect(throws: CancellationError.self) {
            _ = try await request.value
        }
        #expect(await fallback.cancellationCount == 1)

        let rebuiltMeasurement = try #require(try await store.measurement(at: path))

        #expect(rebuiltMeasurement.allocatedBytes == 24_576)
        #expect(rebuiltMeasurement.completed)
        #expect(await fallback.measurementCount == 2)
    }

    @Test func cancellingOneOfTwoFallbackWaitersDoesNotReturnSharedCancellationAsZero() async throws {
        let fallback = GatedDirectorySizeMeasurer(size: 16_384)
        let store = TraversalSnapshotStore(
            roots: [],
            builder: CountingTraversalSnapshotBuilder(
                snapshot: snapshot(root: "/tmp/unused", paths: [])
            ),
            fallback: fallback
        )
        let path = "/tmp/shared-fallback-cancellation/item"
        let cancelledRequest = Task { try await store.measurement(at: path) }
        let survivingRequest = Task { try await store.measurement(at: path) }
        while await fallback.measurementCount == 0 {
            await Task.yield()
        }
        try await Task.sleep(for: .milliseconds(20))

        cancelledRequest.cancel()
        try await Task.sleep(for: .milliseconds(20))
        await fallback.release()

        await #expect(throws: CancellationError.self) {
            _ = try await cancelledRequest.value
        }
        let survivingMeasurement = try #require(try await survivingRequest.value)
        let reusedMeasurement = try #require(try await store.measurement(at: path))

        #expect(survivingMeasurement.allocatedBytes == 16_384)
        #expect(survivingMeasurement.completed)
        #expect(reusedMeasurement.allocatedBytes == 16_384)
        #expect(reusedMeasurement.completed)
        #expect(await fallback.measurementCount == 2)
        #expect(await fallback.cancellationCount == 0)
    }
}

private func snapshot(root: String, paths: [String]) -> TraversalSnapshot {
    TraversalSnapshot(
        root: root,
        directories: Dictionary(
            uniqueKeysWithValues: paths.map {
                ($0, DirectorySizeMeasurement(allocatedBytes: 1, entryCount: 1, completed: true))
            }
        ),
        identities: [:],
        visitedEntryCount: paths.count
    )
}

private actor CountingTraversalSnapshotBuilder: TraversalSnapshotBuilding {
    private let snapshot: TraversalSnapshot
    private var counts: [String: Int] = [:]

    init(snapshot: TraversalSnapshot) {
        self.snapshot = snapshot
    }

    func build(root: String) async throws -> TraversalSnapshot {
        counts[root, default: 0] += 1
        try await Task.sleep(for: .milliseconds(20))
        return snapshot
    }

    func buildCount(for root: String) -> Int {
        counts[root, default: 0]
    }
}

private actor FailOnceTraversalSnapshotBuilder: TraversalSnapshotBuilding {
    private let snapshot: TraversalSnapshot
    private(set) var buildCount = 0

    init(snapshot: TraversalSnapshot) {
        self.snapshot = snapshot
    }

    func build(root: String) async throws -> TraversalSnapshot {
        buildCount += 1
        if buildCount == 1 {
            throw CancellationError()
        }
        return snapshot
    }
}

private actor RootEchoTraversalSnapshotBuilder: TraversalSnapshotBuilding {
    private let target: String
    private(set) var builtRoots: [String] = []

    init(target: String) {
        self.target = target
    }

    func build(root: String) async throws -> TraversalSnapshot {
        builtRoots.append(root)
        return TraversalSnapshot(
            root: root,
            directories: [
                target: DirectorySizeMeasurement(
                    allocatedBytes: Int64(root.count),
                    entryCount: 1,
                    completed: true
                )
            ],
            identities: [:],
            visitedEntryCount: 1
        )
    }
}

private actor CancellationAwareTraversalSnapshotBuilder: TraversalSnapshotBuilding {
    private let snapshot: TraversalSnapshot
    private(set) var buildCount = 0
    private(set) var cancellationCount = 0

    init(snapshot: TraversalSnapshot) {
        self.snapshot = snapshot
    }

    func build(root: String) async throws -> TraversalSnapshot {
        buildCount += 1
        if buildCount == 1 {
            do {
                try await Task.sleep(for: .milliseconds(200))
            } catch is CancellationError {
                cancellationCount += 1
                throw CancellationError()
            }
        }
        return snapshot
    }
}

private actor GatedTraversalSnapshotBuilder: TraversalSnapshotBuilding {
    private let snapshot: TraversalSnapshot
    private var released = false
    private(set) var buildCount = 0
    private(set) var cancellationCount = 0

    init(snapshot: TraversalSnapshot) {
        self.snapshot = snapshot
    }

    func build(root: String) async throws -> TraversalSnapshot {
        buildCount += 1
        do {
            while !released {
                try await Task.sleep(for: .milliseconds(1))
            }
        } catch is CancellationError {
            cancellationCount += 1
            throw CancellationError()
        }
        return snapshot
    }

    func release() {
        released = true
    }
}

private actor CountingDirectorySizeMeasurer: DirectorySizeMeasuring {
    private let size: Int64
    private(set) var measurementCount = 0

    init(size: Int64) {
        self.size = size
    }

    func directorySizeAsync(at path: String) async -> Int64 {
        measurementCount += 1
        try? await Task.sleep(for: .milliseconds(20))
        return size
    }
}

private actor CancellationAwareDirectorySizeMeasurer: DirectorySizeMeasuring {
    private(set) var measurementCount = 0
    private(set) var cancellationCount = 0

    func directorySizeAsync(at path: String) async -> Int64 {
        measurementCount += 1
        do {
            try await Task.sleep(for: .milliseconds(200))
        } catch is CancellationError {
            cancellationCount += 1
        } catch {}
        return 0
    }
}

private actor GatedDirectorySizeMeasurer: DirectorySizeMeasuring {
    private let size: Int64
    private var released = false
    private(set) var measurementCount = 0
    private(set) var cancellationCount = 0

    init(size: Int64) {
        self.size = size
    }

    func directorySizeAsync(at path: String) async -> Int64 {
        measurementCount += 1
        do {
            while !released {
                try await Task.sleep(for: .milliseconds(1))
            }
        } catch is CancellationError {
            cancellationCount += 1
            return 0
        } catch {
            return 0
        }
        return size
    }

    func release() {
        released = true
    }
}

private final class BlockingTraversalState: @unchecked Sendable {
    private let lock = NSLock()
    private var startedValue = false
    private var mayFinishValue = false

    var started: Bool {
        lock.withLock { startedValue }
    }

    var mayFinish: Bool {
        lock.withLock { mayFinishValue }
    }

    func markStarted() {
        lock.withLock { startedValue = true }
    }

    func allowFinish() {
        lock.withLock { mayFinishValue = true }
    }
}

private func withTemporaryDirectory<T: Sendable>(
    _ operation: (URL) async throws -> T
) async throws -> T {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("TraversalSnapshotTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    return try await operation(root)
}
