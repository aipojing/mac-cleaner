import Foundation

/// 大文件模块内的受保护子树：可以展示，但删除由 `DeletionGuard` 拒绝，
/// 失败信息把用户引向负责这部分空间的专门模块。
public struct LargeFileProtectedZone: Sendable, Equatable {
    public let path: String
    /// 负责回收这部分空间的专门模块。
    public let ownerModule: ModuleIdentifier
    /// 内容说明（简体中文），如“容器运行时的虚拟机数据”。
    public let contentDescription: String

    public init(path: String, ownerModule: ModuleIdentifier, contentDescription: String) {
        self.path = path
        self.ownerModule = ownerModule
        self.contentDescription = contentDescription
    }

    /// 删除被拒绝时的失败信息。
    public var rejectionMessage: String {
        "该文件属于\(contentDescription)，大文件模块不会删除；请在「\(ownerModule.displayName)」模块中回收空间"
    }
}

/// 大文件模块受保护子树的唯一定义：删除策略与图形界面共用。
public enum LargeFileProtection {
    private static let containerRuntime = "容器运行时（Colima / Lima / OrbStack）的虚拟机数据"
    private static let modelCache = "HuggingFace 模型缓存"

    /// 受保护子树：`~/.colima`、`~/.lima`、`~/.orbstack` 归容器模块，
    /// `~/.cache/huggingface/hub` 归 AI 工具模块。
    public static func zones(home: String) -> [LargeFileProtectedZone] {
        let base = home.hasSuffix("/") ? String(home.dropLast()) : home
        return [
            LargeFileProtectedZone(path: "\(base)/.colima", ownerModule: .docker, contentDescription: containerRuntime),
            LargeFileProtectedZone(path: "\(base)/.lima", ownerModule: .docker, contentDescription: containerRuntime),
            LargeFileProtectedZone(path: "\(base)/.orbstack", ownerModule: .docker, contentDescription: containerRuntime),
            LargeFileProtectedZone(
                path: "\(base)/.cache/huggingface/hub",
                ownerModule: .aiToolCaches,
                contentDescription: modelCache
            ),
        ]
    }

    /// 路径所在的受保护子树（按路径组件边界比较，只做字面比较，不访问文件系统）。
    public static func zone(containing path: String, home: String) -> LargeFileProtectedZone? {
        zone(containing: path, in: zones(home: home))
    }

    static func zone(containing path: String, in zones: [LargeFileProtectedZone]) -> LargeFileProtectedZone? {
        zones.first { isInside(root: $0.path, path: path) }
    }

    static func isInside(root: String, path: String) -> Bool {
        path == root || path.hasPrefix(root + "/")
    }
}
