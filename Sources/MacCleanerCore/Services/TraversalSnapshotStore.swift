import Foundation

protocol DirectorySizeMeasuring: Sendable {
    func directorySizeAsync(at path: String) async -> Int64
    /// 测量 `path`，同时给出若干后代目录各自的大小。
    func directorySizesAsync(at path: String, including subtrees: Set<String>) async -> DirectorySubtreeSizes
}

extension DirectorySizeMeasuring {
    /// 默认做法：逐个单独测量。`DiskScanner` 覆盖为一次遍历。
    func directorySizesAsync(at path: String, including subtrees: Set<String>) async -> DirectorySubtreeSizes {
        var sizes: [String: Int64] = [:]
        for subtree in subtrees {
            sizes[subtree] = await directorySizeAsync(at: subtree)
        }
        return DirectorySubtreeSizes(total: await directorySizeAsync(at: path), subtrees: sizes)
    }
}

extension DiskScanner: DirectorySizeMeasuring {}

public actor TraversalSnapshotStore {
    private struct BuildingSnapshot {
        let id: UUID
        let task: Task<TraversalSnapshot, Error>
        var waiters: Set<UUID>
    }

    private struct SnapshotWaiter {
        let buildingID: UUID
        let waiterID: UUID
        let task: Task<TraversalSnapshot, Error>
    }

    private enum RootState {
        case building(BuildingSnapshot)
        case ready(TraversalSnapshot)
    }

    /// 回退测量的去重键：同一目录、同一组后代目录只遍历一次。
    private struct FallbackKey: Hashable {
        let path: String
        let subtrees: Set<String>
    }

    private struct FallbackRequest {
        let id: UUID
        let task: Task<DirectorySubtreeSizes, Error>
        var waiters: Set<UUID>
    }

    private struct FallbackWaiter {
        let requestID: UUID
        let waiterID: UUID
        let task: Task<DirectorySubtreeSizes, Error>
    }

    private let roots: [String]
    private let builder: any TraversalSnapshotBuilding
    private let fallback: any DirectorySizeMeasuring
    nonisolated let usesSharedTraversalExecutor: Bool
    private var rootStates: [String: RootState] = [:]
    private var fallbackRequests: [FallbackKey: FallbackRequest] = [:]

    public init(roots: [String]) {
        let executor = FileTraversalExecutor.shared
        self.roots = Array(Set(roots.map(TraversalRootPlanner.normalized))).sorted()
        self.builder = TraversalSnapshotBuilder(executor: executor)
        self.fallback = DiskScanner(executor: executor)
        self.usesSharedTraversalExecutor = true
    }

    package init(roots: [String], executor: FileTraversalExecutor) {
        self.roots = Array(Set(roots.map(TraversalRootPlanner.normalized))).sorted()
        self.builder = TraversalSnapshotBuilder(executor: executor)
        self.fallback = DiskScanner(executor: executor)
        self.usesSharedTraversalExecutor = executor === FileTraversalExecutor.shared
    }

    init(
        roots: [String],
        builder: any TraversalSnapshotBuilding,
        fallback: any DirectorySizeMeasuring = DiskScanner()
    ) {
        self.roots = Array(Set(roots.map(TraversalRootPlanner.normalized))).sorted()
        self.builder = builder
        self.fallback = fallback
        self.usesSharedTraversalExecutor = false
    }

    public func measurement(at path: String) async throws -> DirectorySizeMeasurement? {
        try Task.checkCancellation()
        let normalizedPath = TraversalRootPlanner.normalized(path)
        guard let root = deepestCoveringRoot(for: normalizedPath) else {
            return try await fallbackMeasurement(at: normalizedPath)
        }

        let snapshot = try await snapshot(for: root)
        try Task.checkCancellation()
        return snapshot.measurement(at: normalizedPath)
    }

    /// 测量 `path`，并在同一次遍历里得到若干后代目录的测量。
    ///
    /// 位于声明根之下时直接读快照；否则走一次回退遍历（例如 Rust `target`
    /// 与其 `incremental` 子目录），不再对后代目录单独遍历。缺失的路径不出现在结果里。
    public func measurements(
        at path: String,
        including subtrees: [String]
    ) async throws -> [String: DirectorySizeMeasurement] {
        try Task.checkCancellation()
        let normalizedPath = TraversalRootPlanner.normalized(path)
        let normalizedSubtrees = Dictionary(
            subtrees.map { (TraversalRootPlanner.normalized($0), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        if let root = deepestCoveringRoot(for: normalizedPath) {
            let snapshot = try await snapshot(for: root)
            try Task.checkCancellation()
            var result: [String: DirectorySizeMeasurement] = [:]
            result[path] = snapshot.measurement(at: normalizedPath)
            for (normalized, original) in normalizedSubtrees {
                result[original] = snapshot.measurement(at: normalized)
            }
            return result
        }

        let sizes = try await fallbackSizes(
            for: FallbackKey(path: normalizedPath, subtrees: Set(normalizedSubtrees.keys))
        )
        var result = [path: Self.fallbackMeasurement(sizes.total)]
        for (normalized, original) in normalizedSubtrees {
            result[original] = Self.fallbackMeasurement(sizes.subtrees[normalized] ?? 0)
        }
        return result
    }

    func snapshotForDeclaredRoot(_ root: String) async throws -> TraversalSnapshot? {
        try Task.checkCancellation()
        let normalizedRoot = TraversalRootPlanner.normalized(root)
        guard roots.contains(normalizedRoot) else { return nil }
        return try await snapshot(for: normalizedRoot)
    }

    /// 终止当前 scan 创建且仍在进行中的快照与回退测量。
    /// 已完成的测量无需处理；单个 waiter 的取消语义保持不变。
    public func cancelAll() {
        for state in rootStates.values {
            if case .building(let building) = state {
                building.task.cancel()
            }
        }
        rootStates.removeAll()
        for request in fallbackRequests.values {
            request.task.cancel()
        }
        fallbackRequests.removeAll()
    }

    private func deepestCoveringRoot(for path: String) -> String? {
        roots
            .filter { TraversalRootPlanner.contains($0, path: path) }
            .max { $0.count < $1.count }
    }

    private func snapshot(for root: String) async throws -> TraversalSnapshot {
        if case .ready(let snapshot) = rootStates[root] {
            return snapshot
        }

        let waiterID = UUID()
        let building: BuildingSnapshot
        if case .building(var existing) = rootStates[root] {
            existing.waiters.insert(waiterID)
            rootStates[root] = .building(existing)
            building = existing
        } else {
            let id = UUID()
            let builder = self.builder
            let task = Task { try await builder.build(root: root) }
            building = BuildingSnapshot(id: id, task: task, waiters: [waiterID])
            rootStates[root] = .building(building)
        }
        let waiter = SnapshotWaiter(
            buildingID: building.id,
            waiterID: waiterID,
            task: building.task
        )

        do {
            let snapshot = try await withTaskCancellationHandler {
                try await waiter.task.value
            } onCancel: {
                Task {
                    await self.cancelSnapshotWaiter(waiter, root: root)
                }
            }
            try Task.checkCancellation()
            finishSnapshotWaiter(waiter, root: root, snapshot: snapshot)
            return snapshot
        } catch {
            let callerWasCancelled = Task.isCancelled
            if callerWasCancelled {
                cancelSnapshotWaiter(waiter, root: root)
            } else if case .building(let current) = rootStates[root],
                      current.id == waiter.buildingID {
                rootStates[root] = nil
            }
            if callerWasCancelled {
                throw CancellationError()
            }
            throw error
        }
    }

    private func cancelSnapshotWaiter(_ waiter: SnapshotWaiter, root: String) {
        guard case .building(var current) = rootStates[root],
              current.id == waiter.buildingID,
              current.waiters.remove(waiter.waiterID) != nil else {
            return
        }
        if current.waiters.isEmpty {
            current.task.cancel()
            rootStates[root] = nil
        } else {
            rootStates[root] = .building(current)
        }
    }

    private func finishSnapshotWaiter(
        _ waiter: SnapshotWaiter,
        root: String,
        snapshot: TraversalSnapshot
    ) {
        guard case .building(var current) = rootStates[root],
              current.id == waiter.buildingID,
              current.waiters.remove(waiter.waiterID) != nil else {
            return
        }
        rootStates[root] = .ready(snapshot)
    }

    private func fallbackMeasurement(at path: String) async throws -> DirectorySizeMeasurement {
        let sizes = try await fallbackSizes(for: FallbackKey(path: path, subtrees: []))
        return Self.fallbackMeasurement(sizes.total)
    }

    private static func fallbackMeasurement(_ size: Int64) -> DirectorySizeMeasurement {
        DirectorySizeMeasurement(allocatedBytes: size, entryCount: 0, completed: true)
    }

    private func fallbackSizes(for key: FallbackKey) async throws -> DirectorySubtreeSizes {
        let waiterID = UUID()
        let request: FallbackRequest
        if var existing = fallbackRequests[key] {
            existing.waiters.insert(waiterID)
            fallbackRequests[key] = existing
            request = existing
        } else {
            let id = UUID()
            let fallback = self.fallback
            let task = Task {
                let sizes = key.subtrees.isEmpty
                    ? DirectorySubtreeSizes(total: await fallback.directorySizeAsync(at: key.path), subtrees: [:])
                    : await fallback.directorySizesAsync(at: key.path, including: key.subtrees)
                try Task.checkCancellation()
                return sizes
            }
            request = FallbackRequest(id: id, task: task, waiters: [waiterID])
            fallbackRequests[key] = request
        }
        let waiter = FallbackWaiter(
            requestID: request.id,
            waiterID: waiterID,
            task: request.task
        )

        do {
            let sizes = try await withTaskCancellationHandler {
                try await waiter.task.value
            } onCancel: {
                Task {
                    await self.cancelFallbackWaiter(waiter, key: key)
                }
            }
            try Task.checkCancellation()
            finishFallbackWaiter(waiter, key: key)
            return sizes
        } catch {
            cancelFallbackWaiter(waiter, key: key)
            throw CancellationError()
        }
    }

    private func cancelFallbackWaiter(_ waiter: FallbackWaiter, key: FallbackKey) {
        guard var current = fallbackRequests[key],
              current.id == waiter.requestID,
              current.waiters.remove(waiter.waiterID) != nil else {
            return
        }
        if current.waiters.isEmpty {
            current.task.cancel()
            fallbackRequests[key] = nil
        } else {
            fallbackRequests[key] = current
        }
    }

    private func finishFallbackWaiter(_ waiter: FallbackWaiter, key: FallbackKey) {
        guard var current = fallbackRequests[key],
              current.id == waiter.requestID,
              current.waiters.remove(waiter.waiterID) != nil else {
            return
        }
        fallbackRequests[key] = current.waiters.isEmpty ? nil : current
    }
}
