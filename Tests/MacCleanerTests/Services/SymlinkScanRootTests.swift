import Foundation
import Testing
@testable import MacCleanerCore

@Suite("符号链接扫描根")
struct SymlinkScanRootTests {
    @Test("根是符号链接时不产出条目，并说明指向的目标")
    func symlinkRootIsReportedWithoutAnItem() async throws {
        let home = try TemporaryHome.fixture(files: ["real/a.bin": "data"])
        defer { home.remove() }
        let target = home.path("real")
        let link = home.path("linked")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)

        let outcome = try await SubscanSupport.measuredItems([link], context: ScanContext()) { path, size in
            CleanableItem(path: path, displayName: "链接", size: size, category: .developerCaches)
        }

        #expect(outcome.items.isEmpty)
        #expect(outcome.issues.contains { issue in
            issue.path == link
                && issue.message == "该位置是指向 \(target) 的符号链接，未统计"
        })
        #expect(outcome.issues.allSatisfy { !$0.message.contains("部分内容未能读取") })
    }

    @Test("普通目录仍按测量结果产出条目")
    func ordinaryDirectoryStillProducesAnItem() async throws {
        let home = try TemporaryHome.fixture(files: ["cache/a.bin": "data"])
        defer { home.remove() }
        let directory = home.path("cache")
        let context = ScanContext(traversalStore: TraversalSnapshotStore(roots: [directory]))

        let outcome = try await SubscanSupport.measuredItems(
            [directory],
            context: context
        ) { path, size in
            CleanableItem(path: path, displayName: "缓存", size: size, category: .developerCaches)
        }

        #expect(outcome.items.map(\.path) == [directory])
        #expect((outcome.items.first?.size ?? 0) > 0)
        #expect(outcome.issues.isEmpty)
    }
}
