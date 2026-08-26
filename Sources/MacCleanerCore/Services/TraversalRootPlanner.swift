import Foundation

public enum TraversalRootPlanner {
    public static func minimalRoots(_ paths: [String]) -> [String] {
        let candidates = Set(paths.map(normalized)).sorted {
            let leftDepth = pathComponents(of: $0).count
            let rightDepth = pathComponents(of: $1).count
            return leftDepth == rightDepth ? $0 < $1 : leftDepth < rightDepth
        }

        var roots: [String] = []
        for candidate in candidates where !roots.contains(where: { contains($0, path: candidate) }) {
            roots.append(candidate)
        }
        return roots.sorted()
    }

    static func normalized(_ path: String) -> String {
        (path as NSString).standardizingPath
    }

    static func contains(_ root: String, path: String) -> Bool {
        let normalizedRoot = normalized(root)
        let normalizedPath = normalized(path)
        if normalizedRoot == "/" {
            return normalizedPath.hasPrefix("/")
        }
        return normalizedPath == normalizedRoot || normalizedPath.hasPrefix(normalizedRoot + "/")
    }

    private static func pathComponents(of path: String) -> [String] {
        (path as NSString).pathComponents
    }
}
