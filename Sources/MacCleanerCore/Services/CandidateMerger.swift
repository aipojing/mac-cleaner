import Foundation

/// 跨模块候选合并：消除同一路径和目录覆盖造成的重复。
///
/// 第一阶段按规范化路径合并：主 category 按 `ModuleIdentifier.allCases`
/// 固定优先级选择（与任务完成顺序无关），tags 和来源模块合并排序。
/// 第二阶段消除已被目录候选完整覆盖的子项（按路径组件边界判断）。
///
/// 不同路径即使 (device, inode) 相同也保留为不同可选项：
/// 选择一个路径时不能暗中删除另一个硬链接。符号链接保持自身身份，
/// 不与目标 inode 合并。
public struct CandidateMerger: Sendable {
    public init() {}

    public func merge(_ items: [CleanableItem]) -> [CleanableItem] {
        // 第一阶段：按规范化路径分组合并
        var order: [String] = []
        var groups: [String: [CleanableItem]] = [:]
        for item in items {
            let key = POSIXFileMetadataProvider.normalized(item.path)
            if groups[key] == nil {
                order.append(key)
                groups[key] = []
            }
            groups[key]?.append(item)
        }

        var merged: [CleanableItem] = []
        merged.reserveCapacity(order.count)
        for key in order {
            guard let group = groups[key] else { continue }
            if group.count == 1, group[0].path == key {
                merged.append(group[0])
            } else {
                merged.append(mergeGroup(group, normalizedPath: key))
            }
        }

        return Self.removingCoveredDirectories(from: merged)
    }

    /// 按路径排序后用祖先栈判断覆盖，避免对每个条目扫描全部目录候选。
    /// 只排序下标，返回顺序与输入一致。
    private static func removingCoveredDirectories(from items: [CleanableItem]) -> [CleanableItem] {
        var drop = [Bool](repeating: false, count: items.count)
        var ancestors: [Int] = []
        var droppedAny = false
        let order = items.indices.sorted { items[$0].path < items[$1].path }
        for index in order {
            let path = items[index].path
            while let top = ancestors.last,
                  path != items[top].path,
                  !CandidateCoverage.isStrictDescendant(path, of: items[top].path) {
                ancestors.removeLast()
            }
            if isCovered(items[index], by: ancestors, in: items) {
                drop[index] = true
                droppedAny = true
            }
            if isDirectoryCandidate(items[index]) {
                ancestors.append(index)
            }
        }
        guard droppedAny else { return items }
        return items.indices.compactMap { drop[$0] ? nil : items[$0] }
    }

    /// 任一祖先目录覆盖该条目，且放行规则不成立时，条目应删除。
    private static func isCovered(
        _ item: CleanableItem,
        by ancestors: [Int],
        in items: [CleanableItem]
    ) -> Bool {
        guard let nearest = ancestors.last,
              CandidateCoverage.isStrictDescendant(item.path, of: items[nearest].path) else {
            return false
        }
        if !item.evidenceTags.contains(CandidateCoverage.subArtifactTag) {
            return true
        }
        return ancestors.contains { index in
            CandidateCoverage.isStrictDescendant(item.path, of: items[index].path)
                && !CandidateCoverage.keepsDescendant(item, coveredBy: items[index])
        }
    }

    /// 目录候选判定：身份明确为目录，或身份缺失（虚拟对象/读取失败）。
    /// 身份缺失时按目录处理是保守方向：避免同一子树被父子候选重复计数。
    private static func isDirectoryCandidate(_ item: CleanableItem) -> Bool {
        guard let identity = item.fileIdentity else { return true }
        return identity.kind == .directory
    }

    private func mergeGroup(_ group: [CleanableItem], normalizedPath: String) -> CleanableItem {
        let primary = group.min { lhs, rhs in
            Self.priority(of: lhs.category) < Self.priority(of: rhs.category)
        } ?? group[0]

        let tags = CleanableItem.normalizedTags(group.flatMap(\.evidenceTags))
        let sources = CleanableItem.normalizedSourceModules(group.flatMap(\.sourceModules))
        let identity = group.first(where: { $0.fileIdentity != nil })?.fileIdentity
        let fingerprint = Self.contentFingerprint(primary: primary, group: group)

        return CleanableItem(
            id: primary.id,
            path: normalizedPath,
            displayName: primary.displayName,
            size: group.map(\.size).max() ?? primary.size,
            allocatedSize: group.map(\.allocatedSize).max() ?? primary.allocatedSize,
            category: primary.category,
            subcategory: primary.subcategory,
            evidenceTags: tags,
            fileIdentity: identity,
            linkCount: group.map(\.linkCount).max() ?? 1,
            sourceModules: sources,
            recordedModificationNanoseconds: fingerprint?.mtime,
            recordedContentSize: fingerprint?.size,
            lastActivityDate: group.compactMap(\.lastActivityDate).max()
        )
    }

    /// 主条目有完整指纹时用主条目；否则用组里第一个完整指纹。不把两个条目的字段拼在一起。
    private static func contentFingerprint(
        primary: CleanableItem,
        group: [CleanableItem]
    ) -> (mtime: Int64, size: Int64)? {
        let source = hasContentFingerprint(primary)
            ? primary
            : group.first(where: hasContentFingerprint)
        guard let source,
              let mtime = source.recordedModificationNanoseconds,
              let size = source.recordedContentSize
        else { return nil }
        return (mtime, size)
    }

    private static func hasContentFingerprint(_ item: CleanableItem) -> Bool {
        item.recordedModificationNanoseconds != nil && item.recordedContentSize != nil
    }

    /// 固定优先级：ModuleIdentifier 声明顺序（与 ModuleRegistry 顺序一致）。
    private static func priority(of module: ModuleIdentifier) -> Int {
        ModuleIdentifier.allCases.firstIndex(of: module) ?? 0
    }
}
