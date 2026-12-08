import MacCleanerCore

extension ResultsViewModel {
    /// 模块标题勾选控件的三态：只按可批量清理的条目计算，
    /// 需要逐项确认的条目是否勾选不影响结果。
    func moduleSelectionState(for moduleID: ModuleIdentifier) -> SelectionState {
        let eligibleItems = bulkEligibleItems(for: moduleID)
        let selectedCount = eligibleItems.filter { selectedItemIDs.contains($0.id) }.count
        return SelectionState.of(selected: selectedCount, total: eligibleItems.count)
    }
}
