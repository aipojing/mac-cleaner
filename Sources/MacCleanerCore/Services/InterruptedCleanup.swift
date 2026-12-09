import Foundation

/// 永久删除隔离目录里的清单。进程中断后扫描靠它找回原始路径。
public struct InterruptedCleanupManifest: Codable, Equatable, Sendable {
    public static let fileName = ".mac-cleaner-manifest.json"
    public static let stagePrefix = ".mac-cleaner-stage-"
    public static let tag = "interrupted-cleanup"

    public let originalPath: String
    public let createdAt: Date
    public let pid: Int32

    public init(originalPath: String, createdAt: Date, pid: Int32) {
        self.originalPath = originalPath
        self.createdAt = createdAt
        self.pid = pid
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) -> InterruptedCleanupManifest? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(InterruptedCleanupManifest.self, from: data)
    }

    public static func displayName(originalPath: String?) -> String {
        if let originalPath, !originalPath.isEmpty {
            return "上次清理被中断的残留 \(originalPath)"
        }
        return "上次清理被中断的残留 原始位置未知"
    }
}

/// 在允许根下找出上次清理留下的隔离目录。
public enum InterruptedCleanupScanner {
    public static func items(
        under roots: [String],
        category: ModuleIdentifier
    ) -> [CleanableItem] {
        var found: [CleanableItem] = []
        var seen: Set<String> = []
        let identities = POSIXFileIdentityProvider()
        for root in roots where !seen.contains(root) {
            seen.insert(root)
            found.append(contentsOf: items(in: root, category: category, identities: identities))
        }
        return found
    }

    private static func items(
        in root: String,
        category: ModuleIdentifier,
        identities: POSIXFileIdentityProvider
    ) -> [CleanableItem] {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return []
        }
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey],
            options: []
        ) else {
            return []
        }

        var items: [CleanableItem] = []
        for case let url as URL in enumerator {
            if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                enumerator.skipDescendants()
                continue
            }
            let name = url.lastPathComponent
            guard name.hasPrefix(InterruptedCleanupManifest.stagePrefix) else { continue }
            enumerator.skipDescendants()
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
            guard values?.isDirectory == true else { continue }
            let path = url.path
            let manifestURL = url.appendingPathComponent(InterruptedCleanupManifest.fileName)
            let manifest = (try? Data(contentsOf: manifestURL)).flatMap(InterruptedCleanupManifest.decode)
            let identity = try? identities.identity(at: path)
            items.append(CleanableItem(
                path: path,
                displayName: InterruptedCleanupManifest.displayName(originalPath: manifest?.originalPath),
                size: 0,
                category: category,
                evidenceTags: [InterruptedCleanupManifest.tag],
                fileIdentity: identity
            ))
        }
        return items
    }
}
