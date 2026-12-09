import MacCleanerCore

enum ResultsKeyboardCommand: Equatable {
    case focusSearch
    case toggleCurrent
    case selectVisible
}

enum ResultsKeyboardRouting {
    static func command(key: Character, commandPressed: Bool) -> ResultsKeyboardCommand? {
        if commandPressed, key == "f" || key == "F" { return .focusSearch }
        if commandPressed, key == "a" || key == "A" { return .selectVisible }
        if !commandPressed, key == " " { return .toggleCurrent }
        return nil
    }
}

extension ResultsViewModel {
    /// 搜索或筛选激活时，全选只改当前可见条目；否则仍作用于全部扫描结果。
    private var bulkSelectionScope: [CleanableItem] {
        isSearchActive ? visibleItems : allItems
    }

    /// 未筛选时为“全选可清理项”；筛选或搜索激活时带上当前可见的可批量数量。
    var selectAllButtonTitle: String {
        guard isSearchActive else { return "全选可清理项" }
        let count = visibleItems.filter(isBulkSelectable).count
        return "全选当前结果（\(count)）"
    }

    /// 模块标题勾选控件的三态：只按可批量清理的条目计算，
    /// 需要逐项确认的条目是否勾选不影响结果。搜索或筛选激活时只看可见条目。
    func moduleSelectionState(for moduleID: ModuleIdentifier) -> SelectionState {
        let eligibleItems = bulkEligibleItems(for: moduleID)
        let selectedCount = eligibleItems.filter { selectedItemIDs.contains($0.id) }.count
        return SelectionState.of(selected: selectedCount, total: eligibleItems.count)
    }

    private func isBulkSelectable(_ item: CleanableItem) -> Bool {
        CleanupSelectionPolicy.isExecutable(item)
            && CleanupSelectionPolicy.isBulkEligible(item)
            && protectedZone(for: item) == nil
    }

    func bulkEligibleItems(for moduleID: ModuleIdentifier) -> [CleanableItem] {
        bulkSelectionScope.filter { $0.category == moduleID && isBulkSelectable($0) }
    }

    func hasBulkEligibleItems(for moduleID: ModuleIdentifier) -> Bool {
        !bulkEligibleItems(for: moduleID).isEmpty
    }

    func allBulkEligibleSelected(for moduleID: ModuleIdentifier) -> Bool {
        let items = bulkEligibleItems(for: moduleID)
        return !items.isEmpty && items.allSatisfy { selectedItemIDs.contains($0.id) }
    }

    func toggleModule(_ moduleID: ModuleIdentifier) {
        let eligibleItems = bulkEligibleItems(for: moduleID)
        guard !eligibleItems.isEmpty else { return }
        var ids = selectedItemIDs
        if allBulkEligibleSelected(for: moduleID) {
            for item in eligibleItems {
                ids.remove(item.id)
            }
        } else {
            for item in eligibleItems {
                ids.insert(item.id)
            }
        }
        selectedItemIDs = ids
    }

    func toggleItem(_ item: CleanableItem) {
        // 已被选中的父条目包含的子条目禁用勾选（清理时只删父目录一次）
        guard !isIncludedBySelectedParent(item) else { return }
        // 受保护子树下的大文件由专门模块负责，删除一定会被 guard 拒绝
        guard protectedZone(for: item) == nil else { return }
        // 只作说明的条目（容器数据卷、未运行的运行时等）不可勾选
        guard isSelectable(item) else { return }
        // 无身份的普通文件和符号链接执行时一定会被拒绝
        guard CleanupSelectionPolicy.isExecutable(item) else { return }
        if selectedItemIDs.contains(item.id) {
            selectedItemIDs.remove(item.id)
        } else {
            selectedItemIDs.insert(item.id)
        }
    }

    /// 用户主动点击“全选可清理项”。只选择 Core 批量资格与本地可执行性
    /// 检查都通过的项，不依据 AI 结论或静态推荐。筛选激活时只加入可见项，
    /// 不清除当前看不见的已选条目。
    /// 空格切换当前行。不可勾选的条目保持原状。
    func toggleCurrentItem(_ item: CleanableItem?) {
        guard let item else { return }
        toggleItem(item)
    }

    /// Cmd+A 沿用当前可见范围的全选，不清除看不见的勾选。
    func selectVisibleItems() {
        selectAllEligible()
    }

    func selectAllEligible() {
        let eligibleIDs = CleanupSelectionPolicy.selectAll(
            from: bulkSelectionScope,
            isEligible: isBulkSelectable
        )
        if isSearchActive {
            selectedItemIDs.formUnion(eligibleIDs)
        } else {
            selectedItemIDs = eligibleIDs
        }
    }

    func deselectAll() {
        guard isSearchActive else {
            selectedItemIDs.removeAll()
            return
        }
        selectedItemIDs.subtract(bulkSelectionScope.map(\.id))
    }

    /// 清空全部勾选，包括搜索筛掉的条目和手动勾选的受限条目。
    func clearSelection() {
        selectedItemIDs.removeAll()
        restoredSelectionCount = 0
    }

    func displayedItems(_ items: [CleanableItem]) -> [CleanableItem] {
        guard showsSelectedOnly else { return items }
        return items.filter { selectedItemIDs.contains($0.id) }
    }

    func isSelected(_ item: CleanableItem) -> Bool {
        selectedItemIDs.contains(item.id)
    }

    /// 条目是否允许勾选（说明条目不允许）。
    func isSelectable(_ item: CleanableItem) -> Bool {
        CleanupSelectionPolicy.isSelectable(item)
    }
}
