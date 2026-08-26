import Foundation

public struct DirectorySizeMeasurement: Sendable, Equatable {
    public let allocatedBytes: Int64
    public let entryCount: Int
    public let completed: Bool

    public init(allocatedBytes: Int64, entryCount: Int, completed: Bool) {
        self.allocatedBytes = allocatedBytes
        self.entryCount = entryCount
        self.completed = completed
    }
}

struct TraversalObjectRecord: Sendable, Equatable {
    let path: String
    let identity: FileIdentity
    let allocatedBytes: Int64
    let linkCount: UInt64
}

public struct TraversalSnapshot: Sendable {
    public let root: String
    public let directories: [String: DirectorySizeMeasurement]
    public let identities: [String: FileIdentity]
    public let visitedEntryCount: Int
    let objectRecords: [TraversalObjectRecord]

    public init(
        root: String,
        directories: [String: DirectorySizeMeasurement],
        identities: [String: FileIdentity],
        visitedEntryCount: Int
    ) {
        self.root = TraversalRootPlanner.normalized(root)
        self.directories = directories
        self.identities = identities
        self.visitedEntryCount = visitedEntryCount
        self.objectRecords = []
    }

    init(
        root: String,
        directories: [String: DirectorySizeMeasurement],
        identities: [String: FileIdentity],
        visitedEntryCount: Int,
        objectRecords: [TraversalObjectRecord]
    ) {
        self.root = TraversalRootPlanner.normalized(root)
        self.directories = directories
        self.identities = identities
        self.visitedEntryCount = visitedEntryCount
        self.objectRecords = objectRecords
    }

    public func measurement(at path: String) -> DirectorySizeMeasurement? {
        directories[TraversalRootPlanner.normalized(path)]
    }
}
