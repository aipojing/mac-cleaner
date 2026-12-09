import Foundation
import Testing
@testable import MacCleanerCore

@Suite("多模块清理批次")
struct ModuleCleanupBatchTests {
    @Test("前一个模块成功、后一个抛错时保留两边的结果，并按 allCases 顺序执行")
    func continuesAfterModuleThrows() async throws {
        let order = CleanupCallOrder()
        let modules: [any CleanerModule] = [
            ScriptedCleanModule(identifier: .xcode, displayName: "Xcode", order: order, error: "模拟失败"),
            ScriptedCleanModule(identifier: .developerCaches, displayName: "开发者缓存", order: order, error: nil),
        ]
        let items = [
            CleanableItem(path: "/tmp/bad", displayName: "bad", size: 20, category: .xcode),
            CleanableItem(path: "/tmp/ok", displayName: "ok", size: 10, category: .developerCaches),
        ]

        let outcome = try await ModuleCleanupBatch.run(items: items, modules: modules, dryRun: false)

        #expect(await order.ids == [.developerCaches, .xcode])
        let succeeded = outcome.reports.first { $0.module == .developerCaches }
        let failed = outcome.reports.first { $0.module == .xcode }
        #expect(succeeded?.successCount == 1)
        #expect(succeeded?.deletedItems.first?.path == "/tmp/ok")
        #expect(failed?.failureCount == 1)
        #expect(failed?.failedItems.first?.path == "/tmp/bad")
        #expect(failed?.failedItems.first?.error.contains("模拟失败") == true)
        let summary = ModuleCleanupBatch.summaryLines(for: outcome, dryRun: false) { "\($0) B" }
        let text = summary.joined(separator: "\n")
        #expect(text.contains("成功: 1"))
        #expect(text.contains("失败: 1"))
        #expect(text.contains("模拟失败"))
    }

    @Test("找不到模块时把该模块的条目记为失败")
    func missingModuleIsReported() async throws {
        let items = [
            CleanableItem(path: "/tmp/gone", displayName: "gone", size: 4, category: .docker),
        ]

        let outcome = try await ModuleCleanupBatch.run(items: items, modules: [], dryRun: false)

        #expect(outcome.reports.count == 1)
        #expect(outcome.reports[0].failureCount == 1)
        #expect(outcome.reports[0].failedItems[0].error.contains("找不到清理模块"))
        #expect(outcome.moduleErrors.count == 1)
    }
}

actor CleanupCallOrder {
    private(set) var ids: [ModuleIdentifier] = []

    func append(_ id: ModuleIdentifier) {
        ids.append(id)
    }
}

struct ScriptedCleanModule: CleanerModule {
    let identifier: ModuleIdentifier
    let displayName: String
    let description = "fixture"
    let order: CleanupCallOrder
    let error: String?

    func isAvailable() -> Bool { true }

    func scan(context: ScanContext) async throws -> ScanResult {
        ScanResult(module: identifier, items: [], scanDuration: 0)
    }

    func clean(items: [CleanableItem], dryRun: Bool) async throws -> CleanupReport {
        await order.append(identifier)
        if let error {
            throw ScriptedCleanError(message: error)
        }
        return CleanupReport(
            module: identifier,
            deletedItems: items.map {
                .permanentlyRemoved(path: $0.path, expectedSize: $0.size, verified: true)
            }
        )
    }
}

private struct ScriptedCleanError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
