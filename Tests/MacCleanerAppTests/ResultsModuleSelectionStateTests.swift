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
}
