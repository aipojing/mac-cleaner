import Foundation
import Testing
@testable import MacCleanerCore

@Suite("Interrupted cleanup residue")
struct InterruptedCleanupTests {
    @Test("带清单的隔离目录出现在扫描结果里")
    func manifestStageIsReported() async throws {
        let fixture = try ResidueFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let original = fixture.logs.appendingPathComponent("app.log").path
        let stage = try fixture.makeStage(manifest: InterruptedCleanupManifest(
            originalPath: original,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            pid: 42
        ))
        let item = try await fixture.residue(at: stage)
        #expect(item.displayName.contains(original))
        #expect(!CleanupSelectionPolicy.isBulkEligible(item))
    }

    @Test("清理残留后隔离目录不存在")
    func cleaningRemovesStage() async throws {
        let fixture = try ResidueFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let stage = try fixture.makeStage(manifest: InterruptedCleanupManifest(
            originalPath: "/tmp/original.log",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            pid: 7
        ))
        let item = try await fixture.residue(at: stage)
        let report = try await fixture.module.clean(items: [item], dryRun: false)
        #expect(report.failedItems.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: stage.path))
    }

    @Test("清单缺失或损坏时注明原始位置未知")
    func missingOrCorruptManifestIsReported() async throws {
        let fixture = try ResidueFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let missing = try fixture.makeStage(manifest: nil)
        let corrupt = try fixture.makeStage(manifestData: Data("not-json".utf8))
        let results = try await ScanCoordinator(modules: [fixture.module]).scan()
        let names = results.flatMap(\.items).map(\.displayName)
        let matched = names.filter { $0.contains("原始位置未知") }
        #expect(matched.count == 2)
        #expect(results.flatMap(\.items).contains { $0.path == missing.path })
        #expect(results.flatMap(\.items).contains { $0.path == corrupt.path })
    }

    @Test("中断后不再开始新条目")
    func interruptDoesNotStartItems() throws {
        let fixture = try ResidueFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let file = fixture.logs.appendingPathComponent("keep.log")
        FileManager.default.createFile(atPath: file.path, contents: Data("x".utf8))
        CleanupInterrupt.shared.interrupt()
        defer { CleanupInterrupt.shared.reset() }

        let report = Deleter(policyCatalog: DeletionPolicyCatalog(home: fixture.home.path)).delete(
            items: [
                CleanableItem(
                    path: file.path,
                    displayName: "keep",
                    size: 1,
                    category: .systemLogs
                ),
            ],
            module: .systemLogs,
            dryRun: false,
            useTrash: false
        )
        #expect(report.failedItems.map(\.error) == ["清理已中断，此项未开始"])
        #expect(FileManager.default.fileExists(atPath: file.path))
    }
}

private struct ResidueFixture {
    let home: URL
    let logs: URL
    let module: SystemLogsModule

    init() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("mc-residue-\(UUID().uuidString)", isDirectory: true)
        logs = home.appendingPathComponent("Library/Logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        module = SystemLogsModule(homeDirectory: home)
    }

    func makeStage(manifest: InterruptedCleanupManifest?) throws -> URL {
        let data = try manifest?.encoded()
        return try makeStage(manifestData: data)
    }

    func makeStage(manifestData: Data?) throws -> URL {
        let stage = logs.appendingPathComponent(
            InterruptedCleanupManifest.stagePrefix + UUID().uuidString,
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        if let manifestData {
            try manifestData.write(to: stage.appendingPathComponent(InterruptedCleanupManifest.fileName))
        }
        return stage
    }

    func residue(at stage: URL) async throws -> CleanableItem {
        let results = try await ScanCoordinator(modules: [module]).scan()
        return try #require(results.flatMap(\.items).first { $0.path == stage.path })
    }
}
