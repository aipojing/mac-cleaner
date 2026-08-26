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

public struct TraversalSnapshot: Sendable {
    public let root: String
    public let directories: [String: DirectorySizeMeasurement]
    public let identities: [String: FileIdentity]
    public let visitedEntryCount: Int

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
    }

    public func measurement(at path: String) -> DirectorySizeMeasurement? {
        directories[TraversalRootPlanner.normalized(path)]
    }
}
