import Foundation
import Testing
@testable import MacCleanerCore

/// CLI 集成测试：直接启动已构建的 mac-cleaner 二进制，
/// 验证清理语义收敛后的命令行行为。
@Suite("CLI clean command integration")
struct CLICleanCommandTests {
    /// swift test 运行前会构建整个 package（含可执行文件）。
    private static var cliBinary: String {
        FileManager.default.currentDirectoryPath + "/.build/debug/mac-cleaner"
    }

    @Test("不传模块、profile 或 --all 时拒绝执行")
    func cleanWithoutSelectionIsRejected() async throws {
        let binary = Self.cliBinary
        guard FileManager.default.fileExists(atPath: binary) else {
            Issue.record("CLI 二进制不存在: \(binary)")
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["clean", "--dry-run", "--yes"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()

        let output = String(
            decoding: pipe.fileHandleForReading.readDataToEndOfFile(),
            as: UTF8.self
        )
        #expect(process.terminationStatus != 0)
        #expect(output.contains("请指定模块或 --all"))
    }

    @Test("dry-run 只显示预计可处理事实")
    func dryRunPresentationUsesExpectedFacts() {
        let report = CleanupReport(
            module: .developerCaches,
            deletedItems: [.previewed(path: "/preview", expectedSize: 100)],
            dryRun: true
        )

        let facts = CleanupRunFacts(reports: [report], dryRun: true)
        let lines = CleanupCLIPresentation.lines(for: facts) { "\($0) B" }

        #expect(facts.expectedSize == 100)
        #expect(facts.actualFreed == 0)
        #expect(facts.trashedSize == 0)
        #expect(lines == ["预计可处理: 100 B", "成功: 1  失败: 0"])
        #expect(!lines.joined().contains("已回收"))
        #expect(!lines.joined().contains("实际释放"))
    }

    @Test("permanent 只把已验证永久删除显示为实际释放")
    func permanentPresentationUsesActualFreedFacts() {
        let report = CleanupReport(
            module: .developerCaches,
            deletedItems: [.permanentlyRemoved(
                path: "/removed",
                expectedSize: 100,
                verified: true,
                measuredFreed: 100
            )]
        )

        let lines = CleanupCLIPresentation.lines(
            for: CleanupRunFacts(reports: [report], dryRun: false)
        ) { "\($0) B" }

        #expect(lines == ["实际释放: 100 B", "成功: 1  失败: 0"])
    }

    @Test("trash 只显示废纸篓事实与后续释放条件")
    func trashPresentationDoesNotClaimActualFreed() {
        let report = CleanupReport(
            module: .applicationCaches,
            deletedItems: [.movedToTrash(
                path: "/trash",
                expectedSize: 100,
                verified: true
            )]
        )

        let facts = CleanupRunFacts(reports: [report], dryRun: false)
        let lines = CleanupCLIPresentation.lines(for: facts) { "\($0) B" }

        #expect(facts.actualFreed == 0)
        #expect(lines == [
            "已移入废纸篓: 100 B，清空废纸篓后才释放",
            "成功: 1  失败: 0",
        ])
        #expect(!lines.joined().contains("实际释放"))
    }

    @Test("混合结果分开显示 actual/trash/count 并透出精确恢复路径")
    func mixedPresentationKeepsIndependentFactsAndRecoveryPath() {
        let recoveryPath = "/tmp/exact-recovery-bundle"
        let report = CleanupReport(
            module: .developerCaches,
            deletedItems: [
                .permanentlyRemoved(
                    path: "/removed",
                    expectedSize: 100,
                    verified: true,
                    measuredFreed: 100
                ),
                .movedToTrash(path: "/trash", expectedSize: 200, verified: true),
            ],
            failedItems: [
                FailedItem(
                    path: "/failed",
                    error: "rollback failed",
                    reason: .recoveryRequired,
                    expectedSize: 300,
                    recoveryPath: recoveryPath
                ),
            ]
        )

        let facts = CleanupRunFacts(reports: [report], dryRun: false)
        let lines = CleanupCLIPresentation.lines(for: facts) { "\($0) B" }

        #expect(facts.expectedSize == 300, "失败目标不得进入 expected")
        #expect(lines == [
            "实际释放: 100 B",
            "已移入废纸篓: 200 B，清空废纸篓后才释放",
            "成功: 2  失败: 1",
            "需要恢复: \(recoveryPath)",
        ])
    }

    @Test("任一条目失败都列出路径和原因，并要求非零退出")
    func itemFailureListsPathAndRequiresNonZeroExit() {
        let report = CleanupReport(
            module: .developerCaches,
            failedItems: [
                FailedItem(
                    path: "/tmp/locked",
                    error: "Operation not permitted",
                    reason: .permissionDenied
                ),
            ]
        )
        let outcome = ModuleCleanupBatch.Outcome(reports: [report], moduleErrors: [])
        let lines = CleanupCLIPresentation.failureLines(
            for: CleanupRunFacts(reports: outcome.reports, dryRun: false)
        )

        #expect(ModuleCleanupBatch.hasFailures(outcome))
        #expect(lines == [
            "/tmp/locked: \(FailureReason.permissionDenied.localizedDescription) — Operation not permitted",
        ])

        let clean = ModuleCleanupBatch.Outcome(
            reports: [CleanupReport(module: .developerCaches, dryRun: true)],
            moduleErrors: []
        )
        #expect(!ModuleCleanupBatch.hasFailures(clean))
    }
}
