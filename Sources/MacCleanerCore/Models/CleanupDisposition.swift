import Foundation

/// 条目清理后的去向。与各模块 `clean` 实际调用一致，界面不得另行硬编码。
///
/// 移入废纸篓：应用缓存、AI 工具数据、大文件、重复文件（`useTrash: true`）。
/// 永久删除：开发者缓存（含 Go 模块缓存）、Xcode、项目构建产物、系统日志、
/// Android SDK（`useTrash: false`），以及 iOS 模拟器的 `simctl delete`、
/// Docker 的文件删除与 `prune`。Docker 虚拟磁盘不会被删除，也不进废纸篓，
/// 仍归在永久删除组，执行时由模块拒绝。
public enum CleanupDisposition: String, Sendable, Equatable {
    case permanent
    case trash

    public var title: String {
        switch self {
        case .permanent: return "永久删除"
        case .trash: return "移入废纸篓"
        }
    }
}

public enum CleanupDispositionCatalog {
    public static func disposition(of item: CleanableItem) -> CleanupDisposition {
        switch item.category {
        case .applicationCaches, .aiToolCaches, .largeFiles, .duplicateFiles:
            return .trash
        case .developerCaches, .iosSimulators, .xcode, .projectArtifacts,
             .docker, .systemLogs, .androidSDK:
            return .permanent
        }
    }
}
