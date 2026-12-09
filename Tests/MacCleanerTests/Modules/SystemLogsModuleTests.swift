import Testing
import Foundation
@testable import MacCleanerCore

@Suite("SystemLogsModule Tests")
struct SystemLogsModuleTests {

    /// 隔离的临时主目录 fixture：用户日志（>1MB）、诊断报告、
    /// 已归档崩溃报告、Spindump 各一份，不触碰真实主目录。
    private func makeLogHome() throws -> TemporaryHome {
        let home = try TemporaryHome.fixture(files: [
            "Library/Logs/MyApp/big.log": String(repeating: "x", count: 1_300_000),
            "Library/Logs/DiagnosticReports/a.crash": "a-crash-content-for-size",
            "Library/Logs/DiagnosticReports/Retired/old.crash": "old-crash-content",
            "Library/Logs/Spindump/sample.spindump": "spindump-content",
        ])
        try ageLogCandidates(home)
        return home
    }

    /// 现有夹具代表“可以清理的旧日志”。阈值生效后，把候选路径的修改时间拨到阈值之前。
    private func ageLogCandidates(_ home: TemporaryHome) throws {
        let old = Date().addingTimeInterval(-40 * 24 * 60 * 60)
        let paths = [
            "Library/Logs/MyApp",
            "Library/Logs/DiagnosticReports/a.crash",
            "Library/Logs/DiagnosticReports/Retired/old.crash",
            "Library/Logs/Spindump",
        ]
        for relative in paths {
            let path = home.path(relative)
            guard FileManager.default.fileExists(atPath: path) else { continue }
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: path)
        }
    }

    @Test("Module has correct identifier")
    func correctIdentifier() {
        let module = SystemLogsModule()
        #expect(module.identifier == .systemLogs)
        #expect(module.displayName == "系统日志")
    }

    @Test("Module availability follows fixture home Library/Logs")
    func availabilityCheck() throws {
        let withLogs = try makeLogHome()
        defer { withLogs.remove() }
        #expect(SystemLogsModule(homeDirectory: withLogs.url).isAvailable())

        let withoutLogs = try TemporaryHome.fixture()
        defer { withoutLogs.remove() }
        #expect(!SystemLogsModule(homeDirectory: withoutLogs.url).isAvailable())
    }

    @Test("Scan produces items with system-logs category")
    func scanCategory() async throws {
        let home = try makeLogHome()
        defer { home.remove() }

        let result = try await SystemLogsModule(homeDirectory: home.url).scan(context: ScanContext())
        #expect(!result.items.isEmpty)
        for item in result.items {
            #expect(item.category == .systemLogs)
        }
    }

    @Test("用户日志尺寸来自共享遍历快照")
    func userLogSizeUsesTraversalSnapshot() async throws {
        let home = try TemporaryHome.fixture(files: [
            "Library/Logs/MyApp/tiny.log": "tiny",
        ])
        defer { home.remove() }
        try ageLogCandidates(home)

        let logsRoot = home.path("Library/Logs")
        let appLogPath = home.path("Library/Logs/MyApp")
        let snapshotSize: Int64 = 2 * 1024 * 1024
        let fallback = ModuleDirectoryFallbackRecorder()
        let store = TraversalSnapshotStore(
            roots: [logsRoot],
            builder: ModuleSnapshotBuilder(snapshots: [
                logsRoot: [appLogPath: moduleMeasurement(snapshotSize)],
            ]),
            fallback: fallback
        )
        let module = SystemLogsModule(homeDirectory: home.url)

        let result = try await module.scan(context: ScanContext(traversalStore: store))

        #expect(module.directorySizeRoots == [logsRoot])
        #expect(result.items.first { $0.path == appLogPath }?.size == snapshotSize)
        #expect(await fallback.requestedPaths.isEmpty)
    }

    @Test("Scan items have valid subcategories")
    func scanSubcategories() async throws {
        let home = try makeLogHome()
        defer { home.remove() }

        let result = try await SystemLogsModule(homeDirectory: home.url).scan(context: ScanContext())
        let validSubcategories: Set<String> = [
            "user-logs", "diagnostic-reports", "retired-crashes", "spindump",
        ]
        #expect(!result.items.isEmpty)
        for item in result.items {
            #expect(
                validSubcategories.contains(item.subcategory ?? ""),
                "Invalid subcategory: \(item.subcategory ?? "nil")"
            )
        }
        // fixture 覆盖全部四类来源
        #expect(Set(result.items.compactMap(\.subcategory)) == validSubcategories)
    }

    @Test("Scan items carry log/diagnostic evidence tags")
    func evidenceTags() async throws {
        let home = try makeLogHome()
        defer { home.remove() }

        let result = try await SystemLogsModule(homeDirectory: home.url).scan(context: ScanContext())
        #expect(!result.items.isEmpty)
        for item in result.items {
            #expect(
                item.evidenceTags == ["diagnostic", "log"],
                "Invalid tags: \(item.evidenceTags)"
            )
        }
    }

    @Test("DryRun does not delete logs")
    func dryRunSafety() async throws {
        let home = try makeLogHome()
        defer { home.remove() }

        let module = SystemLogsModule(homeDirectory: home.url)
        let result = try await module.scan(context: ScanContext())
        let firstItem = try #require(result.items.first)

        let report = try await module.clean(items: [firstItem], dryRun: true)
        #expect(report.dryRun)
        #expect(FileManager.default.fileExists(atPath: firstItem.path))
    }

    @Test("Module registered in ModuleRegistry")
    func registeredInRegistry() {
        let module = ModuleRegistry.module(for: .systemLogs)
        #expect(module != nil)
        #expect(module?.identifier == .systemLogs)
    }

    @Test("ModuleIdentifier.systemLogs has correct raw value")
    func moduleIdentifierRawValue() {
        #expect(ModuleIdentifier.systemLogs.rawValue == "system-logs")
    }

    @Test("诊断报告只返回非 Retired 的直接子项")
    func diagnosticReportsPreserveRetired() async throws {
        let home = try TemporaryHome.fixture(
            files: [
                "Library/Logs/DiagnosticReports/a.crash": "a-crash-content-for-size",
                "Library/Logs/DiagnosticReports/Retired/old.crash": "old-crash-content",
            ]
        )
        defer { home.remove() }
        try ageLogCandidates(home)

        let module = SystemLogsModule(homeDirectory: home.url)
        let result = try await module.scan(context: ScanContext())
        let paths = Set(result.items.map(\.path))

        #expect(paths.contains(home.path("Library/Logs/DiagnosticReports/a.crash")))
        #expect(!paths.contains(home.path("Library/Logs/DiagnosticReports")))
        #expect(!paths.contains(home.path("Library/Logs/DiagnosticReports/Retired")))
    }

    @Test("只列出早于阈值的日志")
    func staleThresholdKeepsOnlyOldLogs() async throws {
        let home = try TemporaryHome.fixture(files: [
            "Library/Logs/DiagnosticReports/old.crash": "old",
            "Library/Logs/DiagnosticReports/new.crash": "new",
        ])
        defer { home.remove() }
        let oldPath = home.path("Library/Logs/DiagnosticReports/old.crash")
        let newPath = home.path("Library/Logs/DiagnosticReports/new.crash")
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-40 * 24 * 60 * 60)],
            ofItemAtPath: oldPath
        )

        let result = try await SystemLogsModule(homeDirectory: home.url, staleThresholdDays: 30)
            .scan(context: ScanContext())
        let paths = Set(result.items.map(\.path))

        #expect(paths.contains(oldPath))
        #expect(!paths.contains(newPath))
    }
}
