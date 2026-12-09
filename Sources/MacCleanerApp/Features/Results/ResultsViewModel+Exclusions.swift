import Foundation
import MacCleanerCore

extension ResultsViewModel {
    /// 为这条路径增加永久保留，并把它从当前结果里去掉。
    func ignoreItem(_ item: CleanableItem, using manager: ExclusionManager) async throws {
        try await manager.addRule(.permanentKeep(
            path: item.path,
            label: "以后忽略 \(item.displayName)"
        ))
        await removeExcludedItems(using: manager)
    }

    /// 为父目录增加永久保留，当前结果里该目录下的条目一并去掉。
    func ignoreDirectory(of item: CleanableItem, using manager: ExclusionManager) async throws {
        let parent = (item.path as NSString).deletingLastPathComponent
        guard !parent.isEmpty, parent != item.path else { return }
        try await manager.addRule(.permanentKeep(
            path: parent,
            label: "忽略目录 \((parent as NSString).lastPathComponent)"
        ))
        await removeExcludedItems(using: manager)
    }

    private func removeExcludedItems(using manager: ExclusionManager) async {
        var next: [ScanResult] = []
        for result in results {
            let kept = await manager.applyExclusions(to: result.items, module: result.module)
            if kept.isEmpty && result.issues.isEmpty { continue }
            next.append(ScanResult(
                module: result.module,
                items: kept,
                scanDuration: result.scanDuration,
                issues: result.issues
            ))
        }
        results = next
        replaceStoredItems(next.flatMap(\.items), selectingPaths: [])
    }
}
