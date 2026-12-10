import MacCleanerCore

extension ResultsViewModel {
    /// 把上次实际清理过、且现在仍可批量勾选的路径勾上。
    /// 受限条目即使在记录里也不勾。不可勾选的条目走 `toggleItem` 的现有检查。
    func restoreLastSelection(_ selection: LastCleanupSelection?) {
        guard let selection else { return }
        let before = selectedItemIDs
        for item in allItems where selection.contains(item) {
            guard CleanupSelectionPolicy.isBulkEligible(item) else { continue }
            guard !selectedItemIDs.contains(item.id) else { continue }
            toggleItem(item)
        }
        restoredSelectionCount = selectedItemIDs.subtracting(before).count
    }
}
