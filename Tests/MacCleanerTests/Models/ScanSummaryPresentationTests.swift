import Foundation
import Testing
@testable import MacCleanerCore

@Suite("扫描摘要展示")
struct ScanSummaryPresentationTests {
    @Test("全空时给出空状态")
    func emptyStateOmitsDetails() {
        let results = [
            ScanResult(module: .xcode, items: []),
            ScanResult(module: .docker, items: [])
        ]
        let presentation = ScanSummaryPresentation(results: results)
        #expect(presentation.isEmpty)
        #expect(!presentation.showsDetails)
        #expect(presentation.populatedResults.isEmpty)
        #expect(presentation.failedModules.isEmpty)
        #expect(ScanSummaryPresentation.emptyMessage == "没有发现可清理的内容")
    }

    @Test("部分模块为空时不包含它们，失败模块单独列出")
    func omitsEmptyModulesAndListsFailures() {
        let item = CleanableItem(
            path: "/tmp/xcode-derived",
            displayName: "DerivedData",
            size: 10,
            category: .xcode
        )
        let results = [
            ScanResult(module: .xcode, items: [item]),
            ScanResult(module: .docker, items: []),
            ScanResult(
                module: .systemLogs,
                items: [],
                issues: [ScanIssue(path: "system-logs", reason: .moduleFailed, message: "扫描夹具失败")]
            )
        ]
        let presentation = ScanSummaryPresentation(results: results)
        #expect(presentation.populatedResults.map(\.module) == [.xcode])
        #expect(presentation.populatedResults.first?.totalSize == 10)
        #expect(!presentation.isEmpty)
        #expect(presentation.showsDetails)
        #expect(presentation.failedModuleCount == 1)
        #expect(presentation.failedModules.map(\.module) == [.systemLogs])
        #expect(presentation.failedModules.first?.message == "扫描夹具失败")
    }
}
