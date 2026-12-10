import Foundation

/// 清理项选择策略。
///
/// 产品原则：所有扫描结果默认不选中；只有用户主动操作（逐项勾选、模块全选、
/// 全选可清理项）才会改变选择状态。AI 结论、缓存结果或任何自动流程都不得
/// 调用本策略之外的路径修改选择状态。
public enum CleanupSelectionPolicy {
    /// 扫描完成后的初始选择：永远为空集合。
    public static func initialSelection(from items: [CleanableItem]) -> Set<UUID> {
        _ = items
        return []
    }

    /// 是否允许条目进入模块全选、全局全选或无逐项确认界面的自动清理。
    ///
    /// 普通应用缓存只有 catalog 已明确关联到一个已安装应用时才具备批量资格。
    /// 系统管理、共享归属和未知缓存仍可展示并由图形界面逐项选择；其它模块
    /// 保持既有批量行为。事实标签本身不编码策略，本函数负责解释这些事实。
    ///
    /// 大文件中的虚拟机磁盘、数据库、模型权重与工具状态删除后果难以预估，
    /// 只能在图形界面逐项确认。AI 工具数据中的工作产出、会话记录与
    /// 有改动或状态未知的工作树同样如此。
    public static func isBulkEligible(_ item: CleanableItem) -> Bool {
        guard isSelectable(item) else { return false }
        switch item.category {
        case .applicationCaches:
            return item.evidenceTags.contains("installed-application")
        case .largeFiles:
            return LargeFileClassifier.restrictedTags.isDisjoint(with: item.evidenceTags)
        case .docker:
            // 容器运行时条目按动作判断：全部未使用镜像与已停止的容器只能逐项确认。
            return ContainerRuntimeItem.reference(of: item)?.action.isBulkEligible ?? true
        case .aiToolCaches:
            // 工作产出、会话记录、含用户数据的整目录，以及有改动（或状态未知）的工作树只能逐项确认。
            return AIToolDataTags.restricted.isDisjoint(with: item.evidenceTags)
        default:
            return !item.evidenceTags.contains(InterruptedCleanupManifest.tag)
        }
    }

    /// 是否允许勾选。只作说明的条目（容器数据卷、未运行的运行时、
    /// Docker Desktop 虚拟磁盘）可以展示，但任何入口都不能选中。
    public static func isSelectable(_ item: CleanableItem) -> Bool {
        !item.evidenceTags.contains(ContainerRuntimeItem.informationalTag)
    }

    /// 执行前的本地可执行性。虚拟运行时条目没有文件身份，但仍可执行；
    /// 有文件身份且不是符号链接的普通条目可执行；其余不可执行。
    public static func isExecutable(_ item: CleanableItem) -> Bool {
        if ContainerRuntimeItem.reference(of: item) != nil {
            return true
        }
        guard let identity = item.fileIdentity else { return false }
        return identity.kind != .symbolicLink
    }

    /// 不具备批量资格、只能在图形界面逐项确认的条目说明（命令行跳过提示用）。
    public static func guiOnlyItemsDescription(for module: ModuleIdentifier) -> String {
        switch module {
        case .largeFiles:
            return "虚拟机磁盘、数据库、模型权重或工具状态文件"
        case .docker:
            return "容器镜像、已停止的容器或仅供说明的条目"
        case .aiToolCaches:
            return "工作产出、会话记录、含用户数据的工具目录或可能有未提交改动的 Codex 工作树"
        default:
            return "普通应用缓存"
        }
    }

    /// 用户主动触发“全选”时，只选择通过批量资格与本地可执行性检查的项。
    ///
    /// `isEligible` 由调用方注入（例如排除本地安全 guard 判定为不可执行的目标），
    /// 本策略不读取 AI 风险或推荐判断。
    public static func selectAll(
        from items: [CleanableItem],
        isEligible: (CleanableItem) -> Bool
    ) -> Set<UUID> {
        Set(items.filter { isBulkEligible($0) && isEligible($0) }.map(\.id))
    }
}
