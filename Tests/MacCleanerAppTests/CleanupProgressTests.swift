import Foundation
import MacCleanerCore
import Testing
@testable import DevClean

@MainActor
@Suite("清理进度、停止与预览", .serialized)
struct CleanupProgressTests {
    @Test("处理到第 3 个时停止，已处理的留下，其余标为未执行")
    func stopAfterThreeLeavesTheRestUnstarted() async throws {
        let module = ScriptedCleanModule(identifier: .applicationCaches)
        let items = (1...10).map {
            CleanableItem(path: "/tmp/item-\($0)", displayName: "item-\($0)", size: 1, category: .applicationCaches)
        }
        let viewModel = try makeViewModel()
        viewModel.onProcessedCount = { count in
            if count == 3 { viewModel.stop() }
        }
        await viewModel.runClean(items: items, dryRun: true, modules: [module])

        guard case .done(let summary) = viewModel.state else {
            Issue.record("停止后应进入完成态")
            return
        }
        #expect(summary.successCount == 3)
        #expect(summary.failureCount == 7)
        #expect(summary.failedItems.allSatisfy { $0.error == "清理已中断，此项未开始" })
        #expect(module.dryRunValues == [true])
    }

    @Test("单模块 4 个条目的进度依次是 0.25、0.5、0.75、1")
    func progressFollowsItemCount() async throws {
        let module = ScriptedCleanModule(identifier: .applicationCaches)
        let items = (1...4).map {
            CleanableItem(path: "/tmp/p-\($0)", displayName: "p-\($0)", size: 1, category: .applicationCaches)
        }
        let viewModel = try makeViewModel()
        await viewModel.runClean(items: items, dryRun: true, modules: [module])
        #expect(viewModel.progressSamples == [0.25, 0.5, 0.75, 1])
    }

    @Test("预览只以试运行执行")
    func previewUsesDryRun() async throws {
        let module = ScriptedCleanModule(identifier: .xcode)
        let item = CleanableItem(path: "/tmp/preview", displayName: "preview", size: 4, category: .xcode)
        let viewModel = try makeViewModel()
        await viewModel.runClean(items: [item], dryRun: true, modules: [module])
        #expect(module.dryRunValues == [true])
        #expect(viewModel.previewLines.map(\.message) == ["将永久删除"])
        guard case .done(let summary) = viewModel.state else {
            Issue.record("预览应完成")
            return
        }
        #expect(summary.dryRun)
    }

    private func makeViewModel() throws -> CleanupViewModel {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cleanup-progress-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = CleanupHistoryStore(storePath: directory.appendingPathComponent("history.json").path)
        let exclusions = ExclusionManager(storePath: directory.appendingPathComponent("exclusions.json").path)
        return CleanupViewModel(history: store, exclusions: exclusions)
    }
}

private final class ScriptedCleanModule: CleanerModule, @unchecked Sendable {
    let identifier: ModuleIdentifier
    let displayName = "脚本模块"
    let description = "fixture"
    private let lock = NSLock()
    private var recordedDryRuns: [Bool] = []

    init(identifier: ModuleIdentifier) {
        self.identifier = identifier
    }

    var dryRunValues: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return recordedDryRuns
    }

    private func record(dryRun: Bool) {
        lock.lock()
        recordedDryRuns.append(dryRun)
        lock.unlock()
    }

    func isAvailable() -> Bool { true }

    func scan(context: ScanContext) async throws -> ScanResult {
        ScanResult(module: identifier, items: [])
    }

    func clean(items: [CleanableItem], dryRun: Bool) async throws -> CleanupReport {
        record(dryRun: dryRun)
        var deleted: [CleanedItem] = []
        var failed: [FailedItem] = []
        for (index, item) in items.enumerated() {
            if CleanupInterrupt.shared.isInterrupted {
                failed.append(FailedItem(
                    path: item.path,
                    error: "清理已中断，此项未开始",
                    reason: .unknown,
                    expectedSize: item.size
                ))
                continue
            }
            CleanupItemProgress.report(item.displayName, completed: index + 1, total: items.count)
            deleted.append(.previewed(path: item.path, expectedSize: item.size))
        }
        return CleanupReport(
            module: identifier,
            deletedItems: deleted,
            failedItems: failed,
            dryRun: dryRun
        )
    }
}
