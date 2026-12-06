import Foundation
import Testing
@testable import MacCleanerCore

/// ScanResult.issues 与 CleanableItem.lastActivityDate 的基础契约（M1 前置，A1.22 依赖）。
@Suite("Scan issues and activity date")
struct ScanIssueTests {
    @Test("ScanResult 默认 issues 为空数组")
    func defaultIssuesEmpty() {
        let result = ScanResult(module: .xcode, items: [])
        #expect(result.issues.isEmpty)
    }

    @Test("ScanResultFilter 与跨模块合并保留 issues")
    func filterAndMergePreserveIssues() async {
        let issue = ScanIssue(path: "/nope", reason: .invalidScanRoot, message: "扫描根不存在")
        let result = ScanResult(module: .xcode, items: [], scanDuration: 1, issues: [issue])

        let filtered = await ScanResultFilter(exclusionManager: InMemoryExclusionManager())
            .apply(to: result)
        #expect(filtered.issues == [issue])

        let item = CleanableItem(path: "/tmp/a", displayName: "a", size: 1, category: .xcode)
        let withItem = ScanResult(module: .xcode, items: [item], issues: [issue])
        let merged = ScanCoordinator.mergedResults(from: [withItem])
        #expect(merged[0].issues == [issue])
    }

    @Test("lastActivityDate 默认 nil，复制与合并时保留")
    func lastActivityDatePreserved() {
        let date = Date(timeIntervalSince1970: 1_000_000)
        let plain = CleanableItem(path: "/tmp/p", displayName: "p", size: 1, category: .xcode)
        #expect(plain.lastActivityDate == nil)

        let item = CleanableItem(
            path: "/tmp/x", displayName: "x", size: 1, category: .xcode, lastActivityDate: date
        )
        #expect(item.withFileIdentity(nil).lastActivityDate == date)
        let merged = CandidateMerger().merge([item])
        #expect(merged[0].lastActivityDate == date)
    }
}
