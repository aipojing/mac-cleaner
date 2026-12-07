import Testing
@testable import MacCleanerCore

/// A2.4：vm-disk / database / model-weights / tool-state 大文件条目不具备批量资格。
@Suite("Large file bulk eligibility")
struct LargeFileBulkEligibilityTests {
    private func largeFile(_ kind: String) -> CleanableItem {
        CleanableItem(
            path: "/Users/u/x/\(kind)",
            displayName: kind,
            size: 1,
            category: .largeFiles,
            evidenceTags: ["large-file", kind]
        )
    }

    @Test("A2.4 四类受限标签的大文件条目 isBulkEligible 为 false", arguments: [
        "vm-disk", "database", "model-weights", "tool-state",
    ])
    func restrictedKindsNotBulkEligible(kind: String) {
        #expect(!CleanupSelectionPolicy.isBulkEligible(largeFile(kind)))
    }

    @Test("A2.4 普通 user-file 大文件条目 isBulkEligible 为 true", arguments: [
        "user-file", "archive", "installer", "log", "build-artifact",
    ])
    func ordinaryKindsBulkEligible(kind: String) {
        #expect(CleanupSelectionPolicy.isBulkEligible(largeFile(kind)))
    }

    @Test("A2.4 全选不包含受限条目")
    func selectAllSkipsRestricted() {
        let ordinary = largeFile("user-file")
        let disk = largeFile("vm-disk")
        let ids = CleanupSelectionPolicy.selectAll(from: [ordinary, disk], isEligible: { _ in true })
        #expect(ids == [ordinary.id])
    }

    @Test("A2.4 命令行跳过说明按模块描述被跳过的条目")
    func skippedItemsDescription() {
        #expect(CleanupSelectionPolicy.guiOnlyItemsDescription(for: .applicationCaches) == "普通应用缓存")
        #expect(CleanupSelectionPolicy.guiOnlyItemsDescription(for: .largeFiles) == "虚拟机磁盘、数据库、模型权重或工具状态文件")
    }

    @Test("A2.4 其他模块带同名标签不受影响（只约束大文件模块）")
    func otherModulesUnaffected() {
        let cache = CleanableItem(
            path: "/Users/u/.docker/buildx/cache.db", displayName: "cache.db", size: 1,
            category: .docker, evidenceTags: ["database"]
        )
        #expect(CleanupSelectionPolicy.isBulkEligible(cache))
    }
}
