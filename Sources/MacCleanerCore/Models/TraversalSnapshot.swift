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
    let device: UInt64
    let inode: UInt64
    let allocatedBytes: Int64
    let linkCount: UInt64
}

public struct TraversalSnapshot: Sendable {
    public let root: String
    public let directories: [String: DirectorySizeMeasurement]
    public let identities: [String: FileIdentity]
    public let visitedEntryCount: Int
    let objectRecords: [TraversalObjectRecord]
    let objectAccountingEnabled: Bool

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
        self.objectAccountingEnabled = false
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
        self.objectAccountingEnabled = true
    }

    public func measurement(at path: String) -> DirectorySizeMeasurement? {
        directories[TraversalRootPlanner.normalized(path)]
    }
}
