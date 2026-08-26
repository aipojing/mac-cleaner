import Foundation

protocol DirectorySizeMeasuring: Sendable {
    func directorySizeAsync(at path: String) async -> Int64
}

extension DiskScanner: DirectorySizeMeasuring {}

public actor TraversalSnapshotStore {
    private struct BuildingSnapshot {
        let id: UUID
        let task: Task<TraversalSnapshot, Error>
    }

    private enum RootState {
        case building(BuildingSnapshot)
        case ready(TraversalSnapshot)
    }

    private struct FallbackRequest {
        let id: UUID
        let task: Task<Int64, Never>
    }

    private let roots: [String]
    private let builder: any TraversalSnapshotBuilding
    private let fallback: any DirectorySizeMeasuring
    private var rootStates: [String: RootState] = [:]
    private var fallbackRequests: [String: FallbackRequest] = [:]

    public init(roots: [String]) {
        self.roots = Array(Set(roots.map(TraversalRootPlanner.normalized))).sorted()
        self.builder = TraversalSnapshotBuilder()
        self.fallback = DiskScanner()
    }

    init(
        roots: [String],
        builder: any TraversalSnapshotBuilding,
        fallback: any DirectorySizeMeasuring = DiskScanner()
    ) {
        self.roots = Array(Set(roots.map(TraversalRootPlanner.normalized))).sorted()
        self.builder = builder
        self.fallback = fallback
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

    private func deepestCoveringRoot(for path: String) -> String? {
        roots
            .filter { TraversalRootPlanner.contains($0, path: path) }
            .max { $0.count < $1.count }
    }

    private func snapshot(for root: String) async throws -> TraversalSnapshot {
        if case .ready(let snapshot) = rootStates[root] {
            return snapshot
        }

        let building: BuildingSnapshot
        if case .building(let existing) = rootStates[root] {
            building = existing
        } else {
            let id = UUID()
            let builder = self.builder
            let task = Task { try await builder.build(root: root) }
            building = BuildingSnapshot(id: id, task: task)
            rootStates[root] = .building(building)
        }

        do {
            let snapshot = try await withTaskCancellationHandler {
                try await building.task.value
            } onCancel: {
                building.task.cancel()
            }
            if case .building(let current) = rootStates[root], current.id == building.id {
                rootStates[root] = .ready(snapshot)
            }
            return snapshot
        } catch {
            if case .building(let current) = rootStates[root], current.id == building.id {
                rootStates[root] = nil
            }
            throw error
        }
    }

    private func fallbackMeasurement(at path: String) async throws -> DirectorySizeMeasurement {
        let request: FallbackRequest
        if let existing = fallbackRequests[path] {
            request = existing
        } else {
            let id = UUID()
            let fallback = self.fallback
            let task = Task { await fallback.directorySizeAsync(at: path) }
            request = FallbackRequest(id: id, task: task)
            fallbackRequests[path] = request
        }

        let size = await withTaskCancellationHandler {
            await request.task.value
        } onCancel: {
            request.task.cancel()
        }
        if fallbackRequests[path]?.id == request.id {
            fallbackRequests[path] = nil
        }
        try Task.checkCancellation()
        return DirectorySizeMeasurement(
            allocatedBytes: size,
            entryCount: 0,
            completed: true
        )
    }
}
