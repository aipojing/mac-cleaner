import Foundation

/// 命令行清理项目构建产物时的筛选规则（`clean --project-artifacts`）。
///
/// - 只纳入 `lastActivityDate` 早于 `staleDays` 天前的条目；`staleDays == 0` 表示全部；
///   `lastActivityDate` 为 nil 的条目不纳入。
/// - `incrementalOnly`：Rust 项目只纳入 `incremental` 子条目，其它生态不受影响。
///   否则纳入整个 `target`，子条目按覆盖规则自动去掉。
/// - 其它模块的条目原样通过。`--yes` 不改变以上筛选。
public enum ProjectArtifactSelection {
    public static let defaultStaleDays = 7

    public static func select(
        _ items: [CleanableItem],
        staleDays: Int,
        incrementalOnly: Bool,
        now: Date = Date()
    ) -> [CleanableItem] {
        let cutoff = now.addingTimeInterval(-TimeInterval(max(0, staleDays)) * ProjectArtifactItemFactory.secondsPerDay)
        let projectItems = items.filter { item in
            guard item.category == .projectArtifacts else { return false }
            guard let activity = item.lastActivityDate else { return false }
            if staleDays > 0, activity >= cutoff { return false }
            return includes(item, incrementalOnly: incrementalOnly)
        }
        let kept = Set(CandidateCoverage.removingCovered(projectItems).map(\.id))
        return items.filter { $0.category != .projectArtifacts || kept.contains($0.id) }
    }

    private static func includes(_ item: CleanableItem, incrementalOnly: Bool) -> Bool {
        guard incrementalOnly, item.subcategory == ProjectArtifactRules.cargoEcosystem else { return true }
        return item.evidenceTags.contains(ProjectArtifactRules.incrementalTag)
    }
}
