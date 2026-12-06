import Foundation
import Testing
@testable import MacCleanerCore

/// 父子条目共存规则（项目构建产物的 Rust incremental 子条目）。
@Suite("Candidate coverage")
struct CandidateCoverageTests {
    private func parent(_ module: ModuleIdentifier = .projectArtifacts) -> CleanableItem {
        .fixture(
            path: "/p/proj/target", module: module, tags: ["cargo"],
            kind: .directory, inode: 1, allocatedSize: 1_000
        )
    }

    private func child(tags: [String] = ["cargo", "cargo-incremental", "sub-artifact"]) -> CleanableItem {
        .fixture(
            path: "/p/proj/target/debug/incremental", module: .projectArtifacts, tags: tags,
            kind: .directory, inode: 2, allocatedSize: 400
        )
    }

    @Test("同模块覆盖下带 sub-artifact 标签的后代项保留")
    func keepsSameModuleSubArtifact() {
        let merged = CandidateMerger().merge([parent(), child()])
        #expect(merged.map(\.path).sorted() == ["/p/proj/target", "/p/proj/target/debug/incremental"])
    }

    @Test("A1.19 不带 sub-artifact 标签的后代项仍被删除")
    func removesUntaggedDescendant() {
        let merged = CandidateMerger().merge([parent(), child(tags: ["cargo"])])
        #expect(merged.map(\.path) == ["/p/proj/target"])
    }

    @Test("覆盖者属于其它模块时 sub-artifact 后代项仍被删除")
    func removesSubArtifactCoveredByOtherModule() {
        let merged = CandidateMerger().merge([parent(.developerCaches), child()])
        #expect(merged.map(\.path) == ["/p/proj/target"])
    }

    @Test("A1.16 父子共存时总量只计父条目")
    func totalSizeCountsParentOnce() {
        let result = ScanResult(module: .projectArtifacts, items: [parent(), child()])
        #expect(result.totalSize == 1_000)
    }

    @Test("可回收估算：选中父子只计父；只选子计子")
    func reclaimableDeduplicatesCoverage() {
        let items = [parent(), child()]
        #expect(PhysicalSizeCalculator.estimatedReclaimableBytes(selected: items, allKnownItems: items) == 1_000)
        #expect(PhysicalSizeCalculator.estimatedReclaimableBytes(selected: [items[1]], allKnownItems: items) == 400)
    }

    @Test("removingCovered 只按路径组件边界判断覆盖")
    func removingCoveredUsesComponentBoundary() {
        let items: [CleanableItem] = [
            .fixture(path: "/a/b", inode: 1),
            .fixture(path: "/a/b!x", inode: 2),
            .fixture(path: "/a/b/c", inode: 3),
            .fixture(path: "/a/bc", inode: 4),
        ]
        #expect(CandidateCoverage.removingCovered(items).map(\.path) == ["/a/b", "/a/b!x", "/a/bc"])
    }

    @Test("A1.17 子条目被已选父条目覆盖时判定为已包含")
    func coveredByParentSelection() {
        let p = parent()
        let c = child()
        #expect(CandidateCoverage.coveringItem(of: c, in: [p, c])?.id == p.id)
        #expect(CandidateCoverage.coveringItem(of: p, in: [p, c]) == nil)
    }
}
