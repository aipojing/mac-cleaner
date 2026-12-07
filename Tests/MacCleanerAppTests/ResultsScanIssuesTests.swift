import Foundation
import Testing
import MacCleanerCore
@testable import DevClean

/// M3：结果页模块标题处显示“N 处未能读取”所需的数据（A3.6 / 设计文档第三节第 4 点）。
@MainActor
@Suite("Results scan issues")
struct ResultsScanIssuesTests {
    private func item(_ path: String, module: ModuleIdentifier) -> CleanableItem {
        CleanableItem(path: path, displayName: path, size: 10, category: module)
    }

    @Test("每个模块只返回自己的扫描问题；无问题的模块为空")
    func issuesArePerModule() {
        let issues = [
            ScanIssue(path: "/Users/fixture/.npm", reason: .permissionDenied, message: "没有读取权限，未计入大小"),
            ScanIssue(path: "/Users/fixture/.gradle/caches", reason: .permissionDenied, message: "没有读取权限"),
        ]
        let viewModel = ResultsViewModel(
            results: [
                ScanResult(module: .developerCaches, items: [item("/Users/fixture/.cargo/registry/cache", module: .developerCaches)], issues: issues),
                ScanResult(module: .xcode, items: [item("/Users/fixture/Library/Developer/Xcode/Archives/a", module: .xcode)]),
            ],
            aiService: RecordingAIService()
        )

        #expect(viewModel.scanIssues(for: .developerCaches) == issues)
        #expect(viewModel.scanIssues(for: .xcode).isEmpty)
        #expect(viewModel.scanIssues(for: .docker).isEmpty)
    }
}
