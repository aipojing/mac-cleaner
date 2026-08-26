import Foundation

protocol DirectorySizeMeasuring: Sendable {
    func directorySizeAsync(at path: String) async -> Int64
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

    private struct FallbackRequest {
        let id: UUID
        let task: Task<Int64, Error>
        var waiters: Set<UUID>
    }

    private struct FallbackWaiter {
        let requestID: UUID
        let waiterID: UUID
        let task: Task<Int64, Error>
    }

    private let roots: [String]
    private let builder: any TraversalSnapshotBuilding
    private let fallback: any DirectorySizeMeasuring
    nonisolated let usesSharedTraversalExecutor: Bool
    private var rootStates: [String: RootState] = [:]
    private var fallbackRequests: [String: FallbackRequest] = [:]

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
        let waiterID = UUID()
        let request: FallbackRequest
        if var existing = fallbackRequests[path] {
            existing.waiters.insert(waiterID)
            fallbackRequests[path] = existing
            request = existing
        } else {
            let id = UUID()
            let fallback = self.fallback
            let task = Task {
                let size = await fallback.directorySizeAsync(at: path)
                try Task.checkCancellation()
                return size
            }
            request = FallbackRequest(id: id, task: task, waiters: [waiterID])
            fallbackRequests[path] = request
        }
        let waiter = FallbackWaiter(
            requestID: request.id,
            waiterID: waiterID,
            task: request.task
        )

        do {
            let size = try await withTaskCancellationHandler {
                try await waiter.task.value
            } onCancel: {
                Task {
                    await self.cancelFallbackWaiter(waiter, path: path)
                }
            }
            try Task.checkCancellation()
            finishFallbackWaiter(waiter, path: path)
            return DirectorySizeMeasurement(
                allocatedBytes: size,
                entryCount: 0,
                completed: true
            )
        } catch {
            cancelFallbackWaiter(waiter, path: path)
            throw CancellationError()
        }
    }

    private func cancelFallbackWaiter(_ waiter: FallbackWaiter, path: String) {
        guard var current = fallbackRequests[path],
              current.id == waiter.requestID,
              current.waiters.remove(waiter.waiterID) != nil else {
            return
        }
        if current.waiters.isEmpty {
            current.task.cancel()
            fallbackRequests[path] = nil
        } else {
            fallbackRequests[path] = current
        }
    }

    private func finishFallbackWaiter(_ waiter: FallbackWaiter, path: String) {
        guard var current = fallbackRequests[path],
              current.id == waiter.requestID,
              current.waiters.remove(waiter.waiterID) != nil else {
            return
        }
        fallbackRequests[path] = current.waiters.isEmpty ? nil : current
    }
}
