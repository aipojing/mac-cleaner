import Foundation
import Testing
@testable import MacCleanerCore

@Suite("候选合并性能")
struct CandidateMergerPerformanceTests {
    @Test("两万条嵌套候选在 0.5 秒内合并")
    func mergesTwentyThousandNestedItemsQuickly() {
        var items: [CleanableItem] = []
        items.reserveCapacity(20_000)
        for index in 0..<10_000 {
            let directory = String(format: "/tmp/nest/%05d", index)
            items.append(.fixture(
                path: directory,
                kind: .directory,
                inode: UInt64(index + 1),
                size: 100
            ))
            items.append(.fixture(
                path: directory + "/file",
                kind: .regularFile,
                inode: UInt64(10_000 + index + 1),
                size: 10
            ))
        }

        let clock = ContinuousClock()
        let start = clock.now
        let merged = CandidateMerger().merge(items)
        let elapsed = clock.now - start

        #expect(merged.count == 10_000)
        #expect(elapsed < .milliseconds(500))
    }

    @Test("随机路径集合与原先的双重循环结果一致")
    func matchesQuadraticReferenceOnRandomPaths() {
        var generator = SplitMix64(seed: 0xC0FFEE)
        var items: [CleanableItem] = []
        for index in 0..<400 {
            let parent = Int.random(in: 0..<40, using: &generator)
            let nested = Int.random(in: 0..<4, using: &generator) == 0
            let path = nested ? String(format: "/r/%02d/%03d", parent, index) : String(format: "/r/%03d", index)
            let isDirectory = Int.random(in: 0..<3, using: &generator) == 0 || nested == false && index < 40
            let subArtifact = Int.random(in: 0..<5, using: &generator) == 0
            let module: ModuleIdentifier = Int.random(in: 0..<2, using: &generator) == 0
                ? .projectArtifacts
                : .developerCaches
            items.append(.fixture(
                path: path,
                module: module,
                tags: subArtifact ? [CandidateCoverage.subArtifactTag] : [],
                kind: isDirectory ? .directory : .regularFile,
                inode: UInt64(index + 1),
                withIdentity: Int.random(in: 0..<6, using: &generator) != 0
            ))
        }

        #expect(CandidateMerger().merge(items).map(\.path) == quadraticCoveredPaths(items))
    }
}

/// 改动前的第二阶段：每个条目扫描全部目录候选。
private func quadraticCoveredPaths(_ items: [CleanableItem]) -> [String] {
    let directories = items.filter { item in
        guard let identity = item.fileIdentity else { return true }
        return identity.kind == .directory
    }
    return items.filter { item in
        !directories.contains { directory in
            directory.path != item.path
                && item.path.hasPrefix(directory.path + "/")
                && !CandidateCoverage.keepsDescendant(item, coveredBy: directory)
        }
    }.map(\.path)
}

private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}
