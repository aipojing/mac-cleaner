import Foundation
import Testing
import MacCleanerCore
@testable import DevClean

@MainActor
@Suite("结果页选择派生值")
struct ResultsSelectionDerivedTests {
    @Test("勾选后的大小和父子包含与直接计算一致")
    func derivedValuesMatchDirectCalculation() {
        let parent = item(path: "/proj/target", kind: .directory, inode: 1, size: 1_000)
        let child = item(
            path: "/proj/target/debug/incremental",
            kind: .directory,
            inode: 2,
            size: 400,
            tags: ["cargo", "sub-artifact"]
        )
        let sibling = item(path: "/proj/keep.bin", kind: .regularFile, inode: 3, size: 50)
        let all = [parent, child, sibling]
        let result = ScanResult(module: .projectArtifacts, items: all)
        let viewModel = ResultsViewModel(results: [result], aiService: RecordingAIService())

        viewModel.toggleItem(parent)
        viewModel.toggleItem(sibling)

        let selected = [parent, sibling]
        let byModule = PhysicalSizeCalculator.estimatedReclaimableBytesByModule(
            selected: selected,
            allKnownItems: all
        )
        #expect(viewModel.totalSelectedSize == byModule.values.reduce(0, +))
        #expect(viewModel.selectedSize(for: .projectArtifacts) == byModule[.projectArtifacts, default: 0])
        #expect(viewModel.totalSize == PhysicalSizeCalculator.uniqueAllocatedBytes(in: all))
        #expect(viewModel.moduleTotalSize(for: .projectArtifacts) == result.totalSize)
        #expect(
            viewModel.isIncludedBySelectedParent(child)
                == (CandidateCoverage.coveringItem(of: child, in: selected) != nil)
        )
        #expect(!viewModel.isIncludedBySelectedParent(parent))
    }

    @Test("五千条里一次勾选的派生值更新在 16 毫秒内，全选在 100 毫秒内")
    func selectionUpdateStaysWithinFrameBudget() {
        let items = (0..<5_000).map { index in
            item(
                path: String(format: "/tmp/bench/%05d", index),
                kind: .regularFile,
                inode: UInt64(index + 1),
                size: 1_024
            )
        }
        let viewModel = ResultsViewModel(
            results: [ScanResult(module: .developerCaches, items: items)],
            aiService: RecordingAIService()
        )
        viewModel.selectAllEligible()

        let clock = ContinuousClock()
        let toggleStart = clock.now
        viewModel.toggleItem(items[0])
        readDerivedValues(viewModel, items: items)
        let toggleElapsed = clock.now - toggleStart

        viewModel.deselectAll()
        let selectAllStart = clock.now
        viewModel.selectAllEligible()
        readDerivedValues(viewModel, items: items)
        let selectAllElapsed = clock.now - selectAllStart

        #expect(viewModel.selectedCount == 5_000)
        #expect(toggleElapsed < .milliseconds(16))
        #expect(selectAllElapsed < .milliseconds(100))
    }

    @Test("读取缓存分析时，元数据读取不在主线程")
    func cachedAssessmentMetadataStaysOffMainThread() async {
        let probe = MainThreadProbe()
        let factory = AIAssessmentSubjectFactory(metadataReader: { _ in
            probe.note()
            return nil
        })
        let viewModel = ResultsViewModel(
            results: [ScanResult(module: .developerCaches, items: [
                item(path: "/tmp/bench/one", kind: .regularFile, inode: 1, size: 8),
            ])],
            aiService: RecordingAIService(),
            subjectFactory: factory
        )
        await viewModel.loadCachedAssessments()
        let snapshot = probe.snapshot()
        #expect(snapshot.calls > 0)
        #expect(!snapshot.sawMainThread)
    }

    private func readDerivedValues(_ viewModel: ResultsViewModel, items: [CleanableItem]) {
        _ = viewModel.totalSelectedSize
        _ = viewModel.selectedSize(for: .developerCaches)
        _ = viewModel.totalSize
        _ = viewModel.moduleTotalSize(for: .developerCaches)
        for item in items {
            _ = viewModel.isIncludedBySelectedParent(item)
        }
    }

    private func item(
        path: String,
        kind: FileObjectKind,
        inode: UInt64,
        size: Int64,
        tags: [String] = ["cache"]
    ) -> CleanableItem {
        CleanableItem(
            path: path,
            displayName: (path as NSString).lastPathComponent,
            size: size,
            category: path.hasPrefix("/proj") ? .projectArtifacts : .developerCaches,
            evidenceTags: tags,
            fileIdentity: FileIdentity(device: 1, inode: inode, kind: kind),
            allocatedSize: size
        )
    }
}

final class MainThreadProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var sawMainThread = false

    func note() {
        lock.lock()
        calls += 1
        if Thread.isMainThread { sawMainThread = true }
        lock.unlock()
    }

    func snapshot() -> (calls: Int, sawMainThread: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (calls, sawMainThread)
    }
}
