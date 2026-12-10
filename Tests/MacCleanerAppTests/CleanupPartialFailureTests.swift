import Foundation
import MacCleanerCore
import Testing
@testable import DevClean

@MainActor
@Suite("清理中途失败仍完成并写入历史")
struct CleanupPartialFailureTests {
    @Test("前一个模块成功、后一个抛错时进入完成态，历史只写一次")
    func partialModuleFailureFinishesAndRecordsHistory() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cleanup-history-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = CleanupHistoryStore(
            storePath: directory.appendingPathComponent("history.json").path
        )
        let modules: [any CleanerModule] = [
            PartialFailureCleanModule(identifier: .xcode, displayName: "Xcode", error: "模拟失败"),
            PartialFailureCleanModule(identifier: .developerCaches, displayName: "开发者缓存", error: nil),
        ]
        let items = [
            CleanableItem(path: "/tmp/bad", displayName: "bad", size: 20, category: .xcode),
            CleanableItem(path: "/tmp/ok", displayName: "ok", size: 10, category: .developerCaches),
        ]

        let viewModel = CleanupViewModel(
            history: store,
            exclusions: ExclusionManager(storePath: directory.appendingPathComponent("exclusions.json").path)
        )
        await viewModel.runClean(items: items, dryRun: false, modules: modules)

        guard case .done(let summary) = viewModel.state else {
            Issue.record("清理应进入完成态")
            return
        }
        #expect(summary.successCount == 1)
        #expect(summary.actualFreed == 10)
        #expect(summary.freedIsEstimated)
        #expect(summary.primarySizeLabel == CleanupAccountingCopy.estimatedFreedLabel)
        #expect(summary.accountingNote == CleanupAccountingCopy.basisNote)
        #expect(CleanupAccountingCopy.confirmationMessage(count: 1, sizeText: "10 B")
            .contains(summary.accountingNote))
        #expect(summary.failedItems.map(\.path) == ["/tmp/bad"])
        #expect(summary.failedItems.first?.error.contains("模拟失败") == true)
        #expect(await store.recordCount == 1)
        let records = await store.allRecords
        #expect(records.first?.modules.map(\.moduleID) == ["dev-caches", "xcode"])
    }

    @Test("失败行同时给出原因分类和具体错误")
    func failureRowShowsSpecificError() {
        let item = FailedItem(
            path: "/tmp/locked",
            error: "Operation not permitted",
            reason: .permissionDenied
        )
        let blank = FailedItem(path: "/tmp/blank", error: "   ", reason: .unknown)
        let presentation = CleanupFailureDetailsPresentation(items: [item, blank])

        #expect(presentation.visibleDetails[0].specificError == "Operation not permitted")
        #expect(presentation.visibleDetails[1].specificError == nil)
        #expect(
            presentation.visibleDetails[0].item.reason.localizedDescription
                == FailureReason.permissionDenied.localizedDescription
        )
    }
}

private struct PartialFailureCleanModule: CleanerModule {
    let identifier: ModuleIdentifier
    let displayName: String
    let description = "fixture"
    let error: String?

    func isAvailable() -> Bool { true }

    func scan(context: ScanContext) async throws -> ScanResult {
        ScanResult(module: identifier, items: [], scanDuration: 0)
    }

    func clean(items: [CleanableItem], dryRun: Bool) async throws -> CleanupReport {
        if let error {
            throw PartialFailureCleanError(message: error)
        }
        return CleanupReport(
            module: identifier,
            deletedItems: items.map {
                .permanentlyRemoved(path: $0.path, expectedSize: $0.size, verified: true)
            }
        )
    }
}

private struct PartialFailureCleanError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
