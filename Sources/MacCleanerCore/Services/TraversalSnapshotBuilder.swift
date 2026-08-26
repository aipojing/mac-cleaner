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

    private struct DirectoryAccumulator {
        var allocatedBytes: Int64 = 0
        var entryCount: Int = 0
        var completed = true
    }

    private struct ObjectIdentity: Hashable {
        let device: UInt64
        let inode: UInt64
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

        var accumulators: [String: DirectoryAccumulator] = [:]
        var directories: [String: DirectorySizeMeasurement] = [:]
        var identities: [String: FileIdentity] = [:]
        var objectRecords: [TraversalObjectRecord] = []
        var seenObjects: Set<ObjectIdentity> = []
        var visitedEntryCount = 0

        while let entry = fts_read(traversal) {
            try cancellation.checkCancellation()

            let info = Int32(entry.pointee.fts_info)
            let path = TraversalRootPlanner.normalized(String(cString: entry.pointee.fts_path))
            if info != FTS_DP {
                visitedEntryCount += 1
            }

            switch info {
            case FTS_D:
                accumulators[path] = DirectoryAccumulator()
                identities[path] = identity(from: entry.pointee.fts_statp.pointee, kind: .directory)

            case FTS_DP:
                let accumulator = accumulators.removeValue(forKey: path) ?? DirectoryAccumulator()
                let measurement = DirectorySizeMeasurement(
                    allocatedBytes: accumulator.allocatedBytes,
                    entryCount: accumulator.entryCount,
                    completed: accumulator.completed
                )
                directories[path] = measurement
                add(measurement, to: parentPath(of: path), accumulators: &accumulators)

            case FTS_F, FTS_SL, FTS_SLNONE:
                let statValue = entry.pointee.fts_statp.pointee
                let kind: FileObjectKind = info == FTS_F ? .regularFile : .symbolicLink
                let fileIdentity = identity(from: statValue, kind: kind)
                identities[path] = fileIdentity

                let objectIdentity = ObjectIdentity(
                    device: fileIdentity.device,
                    inode: fileIdentity.inode
                )
                let size = seenObjects.insert(objectIdentity).inserted
                    ? max(0, Int64(statValue.st_blocks)) * 512
                    : 0
                if objectAccounting == .residualPhysicalObjects {
                    objectRecords.append(TraversalObjectRecord(
                        path: path,
                        device: fileIdentity.device,
                        inode: fileIdentity.inode,
                        allocatedBytes: max(0, Int64(statValue.st_blocks)) * 512,
                        linkCount: UInt64(statValue.st_nlink)
                    ))
                }
                addEntry(size: size, to: parentPath(of: path), accumulators: &accumulators)
                ScanProgress.shared.report(path: path)

            case FTS_DNR, FTS_ERR, FTS_NS:
                recordUnreadableEntry(
                    path: path,
                    entry: entry,
                    accumulators: &accumulators,
                    directories: &directories,
                    identities: &identities
                )

            default:
                if let statPointer = entry.pointee.fts_statp {
                    identities[path] = identity(from: statPointer.pointee, kind: .other)
                }
                addEntry(size: 0, to: parentPath(of: path), accumulators: &accumulators)
            }
        }

        try cancellation.checkCancellation()
        if directories[root] == nil {
            directories[root] = DirectorySizeMeasurement(
                allocatedBytes: 0,
                entryCount: 0,
                completed: false
            )
        }
        if objectAccounting == .residualPhysicalObjects {
            return TraversalSnapshot(
                root: root,
                directories: directories,
                identities: identities,
                visitedEntryCount: visitedEntryCount,
                objectRecords: objectRecords
            )
        }
        return TraversalSnapshot(
            root: root,
            directories: directories,
            identities: identities,
            visitedEntryCount: visitedEntryCount
        )
    }

    private static func addEntry(
        size: Int64,
        to parent: String,
        accumulators: inout [String: DirectoryAccumulator]
    ) {
        guard accumulators[parent] != nil else { return }
        accumulators[parent]!.allocatedBytes += size
        accumulators[parent]!.entryCount += 1
    }

    private static func add(
        _ child: DirectorySizeMeasurement,
        to parent: String,
        accumulators: inout [String: DirectoryAccumulator]
    ) {
        guard accumulators[parent] != nil else { return }
        accumulators[parent]!.allocatedBytes += child.allocatedBytes
        accumulators[parent]!.entryCount += child.entryCount
        accumulators[parent]!.completed = accumulators[parent]!.completed && child.completed
    }

    private static func recordUnreadableEntry(
        path: String,
        entry: UnsafeMutablePointer<FTSENT>,
        accumulators: inout [String: DirectoryAccumulator],
        directories: inout [String: DirectorySizeMeasurement],
        identities: inout [String: FileIdentity]
    ) {
        let parent = parentPath(of: path)
        if accumulators[parent] != nil {
            accumulators[parent]!.entryCount += 1
            accumulators[parent]!.completed = false
        }

        guard Int32(entry.pointee.fts_info) == FTS_DNR else { return }
        if let statPointer = entry.pointee.fts_statp {
            identities[path] = identity(from: statPointer.pointee, kind: .directory)
        }
        directories[path] = DirectorySizeMeasurement(
            allocatedBytes: 0,
            entryCount: 0,
            completed: false
        )
    }

    private static func identity(from value: stat, kind: FileObjectKind) -> FileIdentity {
        FileIdentity(
            device: UInt64(value.st_dev),
            inode: UInt64(value.st_ino),
            kind: kind
        )
    }

    private static func parentPath(of path: String) -> String {
        let parent = (path as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    private static func incompleteSnapshot(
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
