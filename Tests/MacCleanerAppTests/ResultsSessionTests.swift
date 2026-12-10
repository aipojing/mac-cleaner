import Foundation
import MacCleanerCore
import Testing
@testable import DevClean

@MainActor
@Suite("结果页状态保持")
struct ResultsSessionTests {
    @Test("勾选后返回摘要再进入，勾选仍在")
    func selectionSurvivesLeavingDetails() {
        var existing: ResultsViewModel?
        let item = cacheItem(path: "/tmp/cache-a")
        func open() -> ResultsViewModel {
            let viewModel = ResultsDetailReuse.viewModel(existing: existing) {
                ResultsViewModel(
                    results: [ScanResult(module: .applicationCaches, items: [item])],
                    aiService: RecordingAIService()
                )
            }
            existing = viewModel
            return viewModel
        }

        let first = open()
        first.toggleItem(item)
        let second = open()
        #expect(second === first)
        #expect(second.selectedCount == 1)
        #expect(second.isSelected(item))
    }

    @Test("有勾选时请求新扫描需要确认")
    func selectionRequiresConfirmation() {
        #expect(ScanRequestGate.decision(hasSelection: true, isScanning: false) == .needsConfirmation)
        #expect(ScanRequestGate.decision(hasSelection: false, isScanning: true) == .needsConfirmation)
        #expect(ScanRequestGate.decision(hasSelection: false, isScanning: false) == .start)
    }

    @Test("清空选择后已选数为 0，包括手动勾选的受限条目")
    func clearSelectionRemovesRestrictedItems() {
        let disk = CleanableItem(
            path: "/tmp/disk.img",
            displayName: "disk.img",
            size: 100,
            category: .largeFiles,
            evidenceTags: ["large-file", LargeFileClassifier.vmDiskTag],
            fileIdentity: FileIdentity(device: 1, inode: 9, kind: .regularFile)
        )
        let viewModel = ResultsViewModel(
            results: [ScanResult(module: .largeFiles, items: [disk])],
            aiService: RecordingAIService()
        )
        #expect(!CleanupSelectionPolicy.isBulkEligible(disk))
        viewModel.toggleItem(disk)
        #expect(viewModel.selectedCount == 1)
        viewModel.clearSelection()
        #expect(viewModel.selectedCount == 0)
        #expect(!viewModel.isSelected(disk))
    }

    @Test("只看已选时列表只保留已勾选条目")
    func selectedOnlyFilter() {
        let kept = cacheItem(path: "/tmp/keep")
        let other = cacheItem(path: "/tmp/other")
        let viewModel = ResultsViewModel(
            results: [ScanResult(module: .applicationCaches, items: [kept, other])],
            aiService: RecordingAIService()
        )
        viewModel.toggleItem(kept)
        viewModel.showsSelectedOnly = true
        #expect(viewModel.displayedItems([kept, other]).map(\.path) == [kept.path])
    }

    private func cacheItem(path: String) -> CleanableItem {
        CleanableItem(
            path: path,
            displayName: URL(fileURLWithPath: path).lastPathComponent,
            size: 8,
            category: .applicationCaches,
            evidenceTags: ["installed-application"],
            fileIdentity: FileIdentity(device: 1, inode: UInt64(path.count), kind: .directory)
        )
    }
}
