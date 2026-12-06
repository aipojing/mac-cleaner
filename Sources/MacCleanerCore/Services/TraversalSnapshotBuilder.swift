import Darwin
import Foundation

protocol TraversalSnapshotBuilding: Sendable {
    func build(root: String) async throws -> TraversalSnapshot
}

enum TraversalObjectAccounting: Sendable {
    case disabled
    case residualPhysicalObjects
}

public struct TraversalSnapshotBuilder: TraversalSnapshotBuilding, Sendable {
    private let executor: FileTraversalExecutor
    private let objectAccounting: TraversalObjectAccounting

    public init() {
        self.executor = .shared
        self.objectAccounting = .disabled
    }

    package init(executor: FileTraversalExecutor) {
        self.executor = executor
        self.objectAccounting = .disabled
    }

    init(
        executor: FileTraversalExecutor = .shared,
        objectAccounting: TraversalObjectAccounting
    ) {
        self.executor = executor
        self.objectAccounting = objectAccounting
    }

    var usesSharedTraversalExecutor: Bool { executor === FileTraversalExecutor.shared }

    public func build(root: String) async throws -> TraversalSnapshot {
        // 根路径只在进入遍历前规范化一次；fts 给出的后代路径都以它为前缀，
        // 名称里不会出现 "."、".." 或 "/"，因此后代路径无需再规范化。
        let normalizedRoot = TraversalRootPlanner.normalized(root)
        let objectAccounting = objectAccounting
        return try await executor.run { cancellation in
            try Self.buildSynchronously(
                root: normalizedRoot,
                cancellation: cancellation,
                objectAccounting: objectAccounting
            )
        }
    }

    private static func buildSynchronously(
        root: String,
        cancellation: TraversalCancellationToken,
        objectAccounting: TraversalObjectAccounting
    ) throws -> TraversalSnapshot {
        let cPath = root.withCString { strdup($0) }
        guard let cPath else {
            return incompleteSnapshot(root: root, objectAccounting: objectAccounting)
        }
        defer { free(cPath) }

        var paths: [UnsafeMutablePointer<CChar>?] = [cPath, nil]
        guard let traversal = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR, nil) else {
            return incompleteSnapshot(root: root, objectAccounting: objectAccounting)
        }
        defer { fts_close(traversal) }

        var state = TraversalSnapshotAccumulator(root: root, objectAccounting: objectAccounting)
        while let entry = fts_read(traversal) {
            try cancellation.checkCancellation()
            state.consume(entry)
        }

        try cancellation.checkCancellation()
        return state.snapshot()
    }

    /// 根无法打开时（`strdup` / `fts_open` 失败）的未完成零值快照。
    static func incompleteSnapshot(
        root: String,
        objectAccounting: TraversalObjectAccounting
    ) -> TraversalSnapshot {
        let snapshot = TraversalSnapshot(
            root: root,
            directories: [
                root: DirectorySizeMeasurement(
                    allocatedBytes: 0,
                    entryCount: 0,
                    completed: false
                )
            ],
            identities: [:],
            visitedEntryCount: 0
        )
        guard objectAccounting == .residualPhysicalObjects else { return snapshot }
        return TraversalSnapshot(
            root: snapshot.root,
            directories: snapshot.directories,
            identities: snapshot.identities,
            visitedEntryCount: snapshot.visitedEntryCount,
            objectRecords: []
        )
    }
}
