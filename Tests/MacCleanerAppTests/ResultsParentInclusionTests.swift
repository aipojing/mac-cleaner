import Foundation
import Testing
import MacCleanerCore
@testable import DevClean

/// 项目构建产物父子条目：选中父条目时子条目显示“已包含”并禁用勾选。
@MainActor
@Suite("Results parent inclusion")
struct ResultsParentInclusionTests {
    private func items() -> (parent: CleanableItem, child: CleanableItem) {
        let parent = CleanableItem(
            path: "/p/proj/target", displayName: "proj/target", size: 1_000,
            category: .projectArtifacts, subcategory: "cargo", evidenceTags: ["cargo"],
            fileIdentity: FileIdentity(device: 1, inode: 1, kind: .directory)
        )
        let child = CleanableItem(
            path: "/p/proj/target/debug/incremental", displayName: "proj/target/debug/incremental", size: 400,
            category: .projectArtifacts, subcategory: "cargo",
            evidenceTags: ["cargo", "cargo-incremental", "sub-artifact"],
            fileIdentity: FileIdentity(device: 1, inode: 2, kind: .directory)
        )
        return (parent, child)
    }

    @Test("选中父条目后子条目为已包含，点击不改变选择，选中大小只计父条目")
    func childIncludedWhenParentSelected() {
        let (parent, child) = items()
        let viewModel = ResultsViewModel(
            results: [ScanResult(module: .projectArtifacts, items: [parent, child])],
            aiService: RecordingAIService()
        )
        #expect(!viewModel.isIncludedBySelectedParent(child))

        viewModel.toggleItem(parent)
        #expect(viewModel.isIncludedBySelectedParent(child))
        #expect(!viewModel.isIncludedBySelectedParent(parent))

        viewModel.toggleItem(child)
        #expect(!viewModel.isSelected(child))
        #expect(viewModel.totalSelectedSize == 1_000)
    }

    @Test("只选子条目时可正常勾选")
    func childSelectableAlone() {
        let (parent, child) = items()
        let viewModel = ResultsViewModel(
            results: [ScanResult(module: .projectArtifacts, items: [parent, child])],
            aiService: RecordingAIService()
        )
        viewModel.toggleItem(child)
        #expect(viewModel.isSelected(child))
        #expect(viewModel.totalSelectedSize == 400)
    }
}
