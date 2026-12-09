import Foundation
import Testing
import MacCleanerCore
@testable import DevClean

@Suite("扫描结果模块全选三态")
@MainActor
struct ResultsModuleSelectionStateTests {
    private struct Fixture {
        let first: CleanableItem
        let second: CleanableItem
        let unknown: CleanableItem
        let developer: CleanableItem
        let viewModel: ResultsViewModel
    }

    private func makeFixture() -> Fixture {
        let first = CleanableItem.appFixture(
            path: "/tmp/module-state/first",
            category: .applicationCaches,
            evidenceTags: ["application-cache", "installed-application"],
            fileIdentity: FileIdentity(device: 1, inode: 31, kind: .directory)
        )
        let second = CleanableItem.appFixture(
            path: "/tmp/module-state/second",
            category: .applicationCaches,
            evidenceTags: ["application-cache", "installed-application"],
            fileIdentity: FileIdentity(device: 1, inode: 32, kind: .directory)
        )
        let unknown = CleanableItem.appFixture(
            path: "/tmp/module-state/unknown",
            category: .applicationCaches,
            evidenceTags: ["application-cache", "unknown"],
            fileIdentity: FileIdentity(device: 1, inode: 33, kind: .directory)
        )
        let developer = CleanableItem.appFixture(
            path: "/tmp/module-state/developer",
            category: .developerCaches,
            evidenceTags: ["cache", "developer-tool"],
            fileIdentity: FileIdentity(device: 1, inode: 34, kind: .directory)
        )
        let viewModel = ResultsViewModel(
            results: [
                ScanResult(module: .applicationCaches, items: [first, second, unknown]),
                ScanResult(module: .developerCaches, items: [developer]),
            ],
            aiService: RecordingAIService()
        )
        return Fixture(
            first: first, second: second, unknown: unknown,
            developer: developer, viewModel: viewModel
        )
    }

    @Test("未选 / 部分 / 全部 三态只按可批量条目计算")
    func moduleStateTracksBulkEligibleItems() {
        let fixture = makeFixture()
        let viewModel = fixture.viewModel

        #expect(viewModel.moduleSelectionState(for: .applicationCaches) == .none)

        viewModel.toggleItem(fixture.unknown)
        #expect(viewModel.moduleSelectionState(for: .applicationCaches) == .none)

        viewModel.toggleItem(fixture.first)
        #expect(viewModel.moduleSelectionState(for: .applicationCaches) == .partial)

        viewModel.toggleItem(fixture.second)
        #expect(viewModel.moduleSelectionState(for: .applicationCaches) == .all)
        #expect(viewModel.moduleSelectionState(for: .developerCaches) == .none)
    }

    @Test("部分已选时点击补齐本模块，再次点击取消，不影响逐项确认条目与其他模块")
    func toggleFromPartialSelectsAllThenClears() {
        let fixture = makeFixture()
        let viewModel = fixture.viewModel
        viewModel.toggleItem(fixture.first)
        viewModel.toggleItem(fixture.unknown)
        viewModel.toggleItem(fixture.developer)

        viewModel.toggleModule(.applicationCaches)
        #expect(viewModel.moduleSelectionState(for: .applicationCaches) == .all)
        #expect(viewModel.selectedItemIDs == Set([
            fixture.first.id, fixture.second.id, fixture.unknown.id, fixture.developer.id,
        ]))

        viewModel.toggleModule(.applicationCaches)
        #expect(viewModel.moduleSelectionState(for: .applicationCaches) == .none)
        #expect(viewModel.selectedItemIDs == Set([fixture.unknown.id, fixture.developer.id]))
        #expect(viewModel.moduleSelectionState(for: .developerCaches) == .all)
    }

    @Test("没有可批量条目的模块为未选且不可用")
    func moduleWithoutBulkEligibleItemsIsNone() {
        let unknown = CleanableItem.appFixture(
            path: "/tmp/module-state/only-unknown",
            category: .applicationCaches,
            evidenceTags: ["application-cache", "unknown"],
            fileIdentity: FileIdentity(device: 1, inode: 41, kind: .directory)
        )
        let viewModel = ResultsViewModel(
            results: [ScanResult(module: .applicationCaches, items: [unknown])],
            aiService: RecordingAIService()
        )
        viewModel.toggleItem(unknown)

        #expect(!viewModel.hasBulkEligibleItems(for: .applicationCaches))
        #expect(viewModel.moduleSelectionState(for: .applicationCaches) == .none)
    }

    @Test("Cmd+F、空格和 Cmd+A 对应搜索、当前行和可见全选")
    func keyboardCommandsMapToResultActions() async {
        #expect(ResultsKeyboardRouting.command(key: "f", commandPressed: true) == .focusSearch)
        #expect(ResultsKeyboardRouting.command(key: "a", commandPressed: true) == .selectVisible)
        #expect(ResultsKeyboardRouting.command(key: " ", commandPressed: false) == .toggleCurrent)
        #expect(ResultsKeyboardRouting.command(key: " ", commandPressed: true) == nil)

        let first = CleanableItem.appFixture(
            path: "/tmp/keys/first",
            category: .applicationCaches,
            evidenceTags: ["application-cache", "installed-application"],
            fileIdentity: FileIdentity(device: 1, inode: 31, kind: .directory)
        )
        let second = CleanableItem.appFixture(
            path: "/tmp/keys/second",
            category: .applicationCaches,
            evidenceTags: ["application-cache", "installed-application"],
            fileIdentity: FileIdentity(device: 1, inode: 32, kind: .directory)
        )
        let developer = CleanableItem.appFixture(
            path: "/tmp/keys/developer",
            category: .developerCaches,
            evidenceTags: ["cache", "developer-tool"],
            fileIdentity: FileIdentity(device: 1, inode: 34, kind: .directory)
        )
        let viewModel = ResultsViewModel(
            results: [
                ScanResult(module: .applicationCaches, items: [first, second]),
                ScanResult(module: .developerCaches, items: [developer]),
            ],
            aiService: RecordingAIService()
        )
        viewModel.toggleCurrentItem(first)
        #expect(viewModel.isSelected(first))
        viewModel.toggleCurrentItem(first)
        #expect(!viewModel.isSelected(first))

        let disk = CleanableItem.appFixture(
            path: "/tmp/module-state/disk.img",
            category: .largeFiles,
            evidenceTags: ["vm-disk"],
            fileIdentity: FileIdentity(device: 1, inode: 90, kind: .regularFile)
        )
        let restricted = ResultsViewModel(
            results: [ScanResult(module: .largeFiles, items: [disk])],
            aiService: RecordingAIService()
        )
        restricted.selectVisibleItems()
        #expect(!restricted.isSelected(disk))
        restricted.toggleCurrentItem(disk)
        #expect(restricted.isSelected(disk))

        viewModel.toggleCurrentItem(first)
        viewModel.searchText = "developer"
        await viewModel.updateSearchResultsImmediatelyForTesting()
        viewModel.selectVisibleItems()
        #expect(viewModel.isSelected(developer))
        #expect(viewModel.isSelected(first))
        #expect(!viewModel.isSelected(second))
    }
}

@Suite("清理报告回写结果")
@MainActor
struct ResultsCleanupReportTests {
    @Test("部分成功时移除成功项，失败项保持勾选，总大小更新")
    func partialSuccessRemovesDeletedItems() {
        let kept = CleanableItem.appFixture(
            path: "/tmp/cleanup-report/kept",
            size: 50,
            category: .applicationCaches,
            fileIdentity: FileIdentity(device: 1, inode: 81, kind: .directory)
        )
        let removedA = CleanableItem.appFixture(
            path: "/tmp/cleanup-report/removed-a",
            size: 100,
            category: .applicationCaches,
            fileIdentity: FileIdentity(device: 1, inode: 82, kind: .directory)
        )
        let removedB = CleanableItem.appFixture(
            path: "/tmp/cleanup-report/removed-b",
            size: 200,
            category: .applicationCaches,
            fileIdentity: FileIdentity(device: 1, inode: 83, kind: .directory)
        )
        let viewModel = ResultsViewModel(
            results: [ScanResult(module: .applicationCaches, items: [removedA, removedB, kept])],
            aiService: RecordingAIService()
        )
        viewModel.toggleItem(removedA)
        viewModel.toggleItem(removedB)
        viewModel.toggleItem(kept)

        viewModel.applyCleanupReports([
            CleanupReport(
                module: .applicationCaches,
                deletedItems: [
                    .permanentlyRemoved(path: removedA.path, expectedSize: 100, verified: true),
                    .permanentlyRemoved(path: removedB.path, expectedSize: 200, verified: true),
                ],
                failedItems: [
                    FailedItem(path: kept.path, error: "busy", reason: .fileInUse, expectedSize: 50),
                ]
            ),
        ])

        #expect(viewModel.allItems.map(\.id) == [kept.id])
        #expect(viewModel.selectedItemIDs == [kept.id])
        #expect(viewModel.totalSize == 50)
    }

    @Test("报告全部失败时结果保持不变")
    func allFailuresLeaveItemsUnchanged() {
        let first = CleanableItem.appFixture(
            path: "/tmp/cleanup-report/fail-a",
            size: 10,
            category: .applicationCaches,
            fileIdentity: FileIdentity(device: 1, inode: 91, kind: .directory)
        )
        let second = CleanableItem.appFixture(
            path: "/tmp/cleanup-report/fail-b",
            size: 20,
            category: .applicationCaches,
            fileIdentity: FileIdentity(device: 1, inode: 92, kind: .directory)
        )
        let viewModel = ResultsViewModel(
            results: [ScanResult(module: .applicationCaches, items: [first, second])],
            aiService: RecordingAIService()
        )
        viewModel.toggleItem(first)
        let ids = viewModel.allItems.map(\.id)
        let selected = viewModel.selectedItemIDs
        let size = viewModel.totalSize

        viewModel.applyCleanupReports([
            CleanupReport(
                module: .applicationCaches,
                failedItems: [
                    FailedItem(path: first.path, error: "busy", reason: .fileInUse, expectedSize: 10),
                    FailedItem(path: second.path, error: "busy", reason: .fileInUse, expectedSize: 20),
                ]
            ),
        ])

        #expect(viewModel.allItems.map(\.id) == ids)
        #expect(viewModel.selectedItemIDs == selected)
        #expect(viewModel.totalSize == size)
    }
}
