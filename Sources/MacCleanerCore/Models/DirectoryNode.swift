import Foundation

public final class DirectoryNode: @unchecked Sendable, Identifiable {
    public let id: UUID
    public let name: String
    public let path: String
    public let size: Int64
    public let children: [DirectoryNode]
    public let isDirectory: Bool

    public init(name: String, path: String, size: Int64, children: [DirectoryNode] = [], isDirectory: Bool = true) {
        self.id = UUID()
        self.name = name
        self.path = path
        self.size = size
        self.children = children
        self.isDirectory = isDirectory
    }

    public var formattedSize: String {
        SizeFormatter.format(bytes: size)
    }

    /// 去掉一个后代，并把腾出的大小从它的每一级祖先上减去。
    public func removingDescendant(at path: String) -> DirectoryNode {
        let (nextChildren, removed) = withoutDescendant(path)
        return DirectoryNode(
            name: name,
            path: self.path,
            size: max(0, size - removed),
            children: nextChildren,
            isDirectory: isDirectory
        )
    }

    private func withoutDescendant(_ path: String) -> ([DirectoryNode], Int64) {
        var removed: Int64 = 0
        var next: [DirectoryNode] = []
        next.reserveCapacity(children.count)
        for child in children {
            if child.path == path {
                removed += child.size
                continue
            }
            if Self.contains(root: child.path, path: path) {
                let updated = child.removingDescendant(at: path)
                removed += child.size - updated.size
                next.append(updated)
            } else {
                next.append(child)
            }
        }
        return (next, removed)
    }

    private static func contains(root: String, path: String) -> Bool {
        guard !root.isEmpty else { return false }
        return path == root || path.hasPrefix(root + "/")
    }
}
