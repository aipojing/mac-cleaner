import Foundation
import Testing
@testable import MacCleanerCore

/// 本分支改动文件中此前未被覆盖的小分支。
@Suite("覆盖率补充")
struct CoverageGapTests {
    @Test("每个模块都有中文说明")
    func everyModuleHasDescription() {
        for module in ModuleIdentifier.allCases {
            #expect(!module.description.isEmpty, "\(module) 缺少说明")
            #expect(!module.displayName.isEmpty)
        }
    }

    @Test("原子计数：递增、存储与释放")
    func managedAtomicStoresAndIncrements() {
        let atomic = ManagedAtomic<Int>(5)
        #expect(atomic.wrappingIncrementThenLoad(ordering: .relaxed) == 6)
        atomic.store(0, ordering: .relaxed)
        #expect(atomic.wrappingIncrementThenLoad(ordering: .relaxed) == 1)
    }

    @Test("扫描进度：每 200 次上报更新一次路径，reset 清空")
    func scanProgressReportsAndResets() {
        let progress = ScanProgress.shared
        progress.reset()
        for index in 1...200 {
            progress.report(path: "/fixture/\(index)")
        }
        #expect(progress.currentPath == "/fixture/200")
        progress.reset()
        #expect(progress.currentPath.isEmpty)
    }

    @Test("快照构建：根无法打开时返回未完成的零值快照；两种记账模式都没有对象记录", arguments: [
        TraversalObjectAccounting.disabled,
        TraversalObjectAccounting.residualPhysicalObjects,
    ])
    func unopenableRootYieldsIncompleteSnapshot(accounting: TraversalObjectAccounting) {
        let snapshot = TraversalSnapshotBuilder.incompleteSnapshot(root: "/missing", objectAccounting: accounting)

        #expect(snapshot.directories["/missing"]?.completed == false)
        #expect(snapshot.directories["/missing"]?.allocatedBytes == 0)
        #expect(snapshot.visitedEntryCount == 0)
        #expect(snapshot.objectRecords.isEmpty)
    }
}
