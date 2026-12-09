import Foundation
import MacCleanerCore

/// 结果列表不变时的体积合计。构造时算一次，行和模块头只查表。
struct ResultsItemTotals: Equatable, Sendable {
    var totalSize: Int64
    var moduleSizes: [ModuleIdentifier: Int64]
    var hasMultiLink: Bool

    init(results: [ScanResult], items: [CleanableItem]) {
        totalSize = PhysicalSizeCalculator.uniqueAllocatedBytes(in: items)
        var sizes: [ModuleIdentifier: Int64] = [:]
        sizes.reserveCapacity(results.count)
        for result in results {
            sizes[result.module] = result.totalSize
        }
        moduleSizes = sizes
        hasMultiLink = items.contains { $0.linkCount > 1 }
    }
}

/// 一次选择变化算出的派生值。覆盖关系用祖先路径集合，避免每行再扫全部已选项。
struct ResultsSelectionDerived: Equatable, Sendable {
    var totalSelectedSize: Int64
    var selectedSizeByModule: [ModuleIdentifier: Int64]
    var coveredBySelectedAncestor: Set<UUID>

    init(items: [CleanableItem], selectedIDs: Set<UUID>, hasMultiLink: Bool) {
        let covered = Self.coveredIDs(items: items, selectedIDs: selectedIDs)
        let byModule = Self.moduleSizes(
            items: items,
            selectedIDs: selectedIDs,
            covered: covered,
            hasMultiLink: hasMultiLink
        )
        totalSelectedSize = byModule.values.reduce(0, +)
        selectedSizeByModule = byModule
        coveredBySelectedAncestor = covered
    }

    /// 没有硬链接、没有重复 inode 时直接按模块相加。其余情况交给原来的计算器。
    private static func moduleSizes(
        items: [CleanableItem],
        selectedIDs: Set<UUID>,
        covered: Set<UUID>,
        hasMultiLink: Bool
    ) -> [ModuleIdentifier: Int64] {
        if !hasMultiLink, let sums = directSums(items: items, selectedIDs: selectedIDs, covered: covered) {
            return sums
        }
        let uncovered = items.filter { selectedIDs.contains($0.id) && !covered.contains($0.id) }
        return PhysicalSizeCalculator.estimatedReclaimableBytesByModule(
            selected: uncovered,
            allKnownItems: items,
            coverageAlreadyApplied: true
        )
    }

    private struct ObjectKey: Hashable {
        let device: UInt64
        let inode: UInt64
    }

    /// 同一 inode 只计第一次。出现重复 inode 时返回 nil，改走完整计算器。
    private static func directSums(
        items: [CleanableItem],
        selectedIDs: Set<UUID>,
        covered: Set<UUID>
    ) -> [ModuleIdentifier: Int64]? {
        var seen = Set<ObjectKey>()
        var sums: [ModuleIdentifier: Int64] = [:]
        for item in items where selectedIDs.contains(item.id) && !covered.contains(item.id) {
            guard let identity = item.fileIdentity else {
                sums[item.category, default: 0] += item.allocatedSize
                continue
            }
            let key = ObjectKey(device: identity.device, inode: identity.inode)
            guard seen.insert(key).inserted else { return nil }
            sums[item.category, default: 0] += item.allocatedSize
        }
        return sums
    }

    /// 按已选路径的字节长度分桶。查祖先时只看同长度的桶，平铺文件不会逐条分配父路径。
    private static func coveredIDs(
        items: [CleanableItem],
        selectedIDs: Set<UUID>
    ) -> Set<UUID> {
        guard !selectedIDs.isEmpty else { return [] }
        // 祖先路径一定更短。没有任何条目比最短的已选路径更长时，不可能有覆盖。
        var shortestSelected = Int.max
        var longestItem = 0
        for item in items {
            let length = item.path.utf8.count
            longestItem = max(longestItem, length)
            if selectedIDs.contains(item.id) {
                shortestSelected = min(shortestSelected, length)
            }
        }
        if longestItem <= shortestSelected { return [] }

        var byLength: [Int: [String]] = [:]
        for item in items where selectedIDs.contains(item.id) {
            byLength[item.path.utf8.count, default: []].append(item.path)
        }
        var covered = Set<UUID>()
        for item in items where hasSelectedAncestor(item.path, byLength: byLength) {
            covered.insert(item.id)
        }
        return covered
    }

    /// 与 `CandidateCoverage.coveringItem` 同一条路径组件规则：父路径在已选集合里即覆盖。
    private static func hasSelectedAncestor(
        _ path: String,
        byLength: [Int: [String]]
    ) -> Bool {
        if path != "/", byLength[1]?.contains("/") == true { return true }
        var count = 0
        for byte in path.utf8 {
            if byte == UInt8(ascii: "/"), count > 0, let candidates = byLength[count] {
                for candidate in candidates where path.hasPrefix(candidate) {
                    return true
                }
            }
            count += 1
        }
        return false
    }
}

/// 分析主体的构造离开主线程。调用方只拿已经建好的主体。
enum ResultsAssessmentWork {
    static func subjects(
        for items: [CleanableItem],
        factory: AIAssessmentSubjectFactory
    ) async -> [(item: CleanableItem, subject: AIAssessmentSubject)] {
        await Task.detached(priority: .userInitiated) {
            items.compactMap { item -> (item: CleanableItem, subject: AIAssessmentSubject)? in
                guard let subject = try? factory.cleanupSubject(for: item) else { return nil }
                return (item, subject)
            }
        }.value
    }
}
