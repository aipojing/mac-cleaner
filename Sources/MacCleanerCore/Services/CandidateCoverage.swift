import Foundation

/// 父子条目覆盖规则的唯一来源。
///
/// 项目构建产物模块会为 Rust `target` 同时产出父条目与 `incremental`
/// 子条目（带 `sub-artifact` 标签）。合并、统计与清理三处都通过这里
/// 判断“一个条目是否被集合内另一条目的路径覆盖”，保证行为一致：
/// - 合并：同模块覆盖下的 `sub-artifact` 后代项保留，其余后代项删除；
/// - 统计：求和前去掉被覆盖的条目，父子不重复计数；
/// - 清理：去掉被已选父条目覆盖的子条目，只删父目录一次。
public enum CandidateCoverage {
    public static let subArtifactTag = "sub-artifact"

    /// `path` 是否严格位于 `ancestor` 之下（按路径组件边界）。
    public static func isStrictDescendant(_ path: String, of ancestor: String) -> Bool {
        guard path != ancestor else { return false }
        let prefix = ancestor.hasSuffix("/") ? ancestor : ancestor + "/"
        return path.hasPrefix(prefix)
    }

    /// 合并第二阶段的放行规则：后代带 `sub-artifact` 标签，
    /// 且覆盖它的目录候选属于同一模块。
    public static func keepsDescendant(_ descendant: CleanableItem, coveredBy cover: CleanableItem) -> Bool {
        descendant.evidenceTags.contains(subArtifactTag) && descendant.category == cover.category
    }

    /// 去掉被集合内另一条目路径覆盖的条目，保持原有顺序。
    /// 按祖先路径逐级查集合，复杂度 O(n × 路径深度)。
    public static func removingCovered(_ items: [CleanableItem]) -> [CleanableItem] {
        guard items.count > 1 else { return items }
        let paths = Set(items.map(\.path))
        return items.filter { !hasCoveringAncestor($0.path, in: paths) }
    }

    /// 返回集合内覆盖 `item` 的条目（最近的祖先），没有时返回 nil。
    public static func coveringItem(of item: CleanableItem, in items: [CleanableItem]) -> CleanableItem? {
        items
            .filter { isStrictDescendant(item.path, of: $0.path) }
            .max { $0.path.count < $1.path.count }
    }

    private static func hasCoveringAncestor(_ path: String, in paths: Set<String>) -> Bool {
        var current = path
        while let slash = current.lastIndex(of: "/"), slash != current.startIndex {
            current = String(current[..<slash])
            if paths.contains(current) { return true }
        }
        return path != "/" && paths.contains("/")
    }
}
