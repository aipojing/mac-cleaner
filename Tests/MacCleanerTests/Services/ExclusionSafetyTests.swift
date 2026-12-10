import Foundation
import Testing
@testable import MacCleanerCore

@Suite("排除规则安全")
struct ExclusionSafetyTests {
    @Test("非法规则文件保留为备份，添加规则不覆盖备份，清理入口报错")
    func corruptStoreBlocksCleanupAndPreservesBackup() async throws {
        let directory = NSTemporaryDirectory() + "exclusion-corrupt-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }

        let store = directory + "/exclusions.json"
        let original = Data("{ this is not json".utf8)
        try original.write(to: URL(fileURLWithPath: store))

        let manager = ExclusionManager(storePath: store)
        let backups = try FileManager.default.contentsOfDirectory(atPath: directory)
            .filter { $0.contains(".corrupt-") }
        let backupName = try #require(backups.first)
        let backup = directory + "/" + backupName
        #expect(try Data(contentsOf: URL(fileURLWithPath: backup)) == original)

        await #expect(throws: (any Error).self) {
            try await manager.addRule(.permanentKeep(path: directory + "/keep", label: "keep"))
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: backup)) == original)

        let target = directory + "/victim"
        try Data("x".utf8).write(to: URL(fileURLWithPath: target))
        let item = CleanableItem(path: target, displayName: "victim", size: 1, category: .developerCaches)
        await #expect(throws: (any Error).self) {
            _ = try await ModuleCleanupBatch.run(
                items: [item],
                modules: [DeletingCleanModule(root: directory)],
                dryRun: false,
                exclusions: manager
            )
        }
        #expect(FileManager.default.fileExists(atPath: target))
        let message = try await #require(manager.cleanupBlockedMessage())
        #expect(message.contains("损坏"))
        #expect(message.contains(backup))
    }

    @Test("永久保留路径的祖先目录被排除，无关目录保留")
    func ancestorOfPermanentKeepIsExcluded() async throws {
        let store = NSTemporaryDirectory() + "exclusion-ancestor-\(UUID().uuidString).json"
        defer { try? FileManager.default.removeItem(atPath: store) }
        let manager = ExclusionManager(storePath: store)
        try await manager.addRule(.permanentKeep(path: "/p/target/keep", label: "keep"))

        let filtered = await manager.applyExclusions(
            to: [
                CleanableItem(path: "/p/target", displayName: "target", size: 1, category: .developerCaches),
                CleanableItem(path: "/p/other", displayName: "other", size: 1, category: .developerCaches),
            ],
            module: .developerCaches
        )
        #expect(filtered.map(\.path) == ["/p/other"])
    }

    @Test("模块范围按条目的 sourceModules 判断")
    func moduleScopeUsesSourceModules() async throws {
        let store = NSTemporaryDirectory() + "exclusion-source-\(UUID().uuidString).json"
        defer { try? FileManager.default.removeItem(atPath: store) }
        let manager = ExclusionManager(storePath: store)
        try await manager.addRule(ExclusionRule.pathExclusion(
            pattern: "/secret",
            label: "caches",
            modules: [ModuleIdentifier.applicationCaches.rawValue]
        ))

        let item = CleanableItem(
            path: "/secret",
            displayName: "secret",
            size: 10,
            category: .aiToolCaches,
            sourceModules: [.applicationCaches]
        )
        let filtered = await manager.applyExclusions(to: [item], module: .aiToolCaches)
        #expect(filtered.isEmpty)
    }

    @Test("扫描之后新增的规则会在清理前拦住命中的文件")
    func ruleAddedAfterScanPreventsDeletion() async throws {
        let directory = NSTemporaryDirectory() + "exclusion-late-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let keep = directory + "/keep.txt"
        let drop = directory + "/drop.txt"
        try Data("keep".utf8).write(to: URL(fileURLWithPath: keep))
        try Data("drop".utf8).write(to: URL(fileURLWithPath: drop))

        let manager = ExclusionManager(storePath: directory + "/exclusions.json")
        let items = [keep, drop].map {
            CleanableItem(path: $0, displayName: URL(fileURLWithPath: $0).lastPathComponent, size: 4, category: .developerCaches)
        }
        try await manager.addRule(.permanentKeep(path: keep, label: "keep"))

        let outcome = try await ModuleCleanupBatch.run(
            items: items,
            modules: [DeletingCleanModule(root: directory)],
            dryRun: false,
            exclusions: manager
        )

        #expect(FileManager.default.fileExists(atPath: keep))
        #expect(!FileManager.default.fileExists(atPath: drop))
        let failures = outcome.reports.flatMap(\.failedItems)
        #expect(failures.contains { $0.path == keep && $0.error == "命中排除规则" })
    }
}

private struct DeletingCleanModule: CleanerModule {
    let root: String
    let identifier = ModuleIdentifier.developerCaches
    let displayName = "开发者缓存"
    let description = "fixture"

    func isAvailable() -> Bool { true }

    func scan(context: ScanContext) async throws -> ScanResult {
        ScanResult(module: identifier, items: [], scanDuration: 0)
    }

    func clean(items: [CleanableItem], dryRun: Bool) async throws -> CleanupReport {
        var deleted: [CleanedItem] = []
        for item in items {
            guard item.path.hasPrefix(root + "/") else { continue }
            if !dryRun {
                try FileManager.default.removeItem(atPath: item.path)
            }
            deleted.append(.permanentlyRemoved(path: item.path, expectedSize: item.size, verified: true))
        }
        return CleanupReport(module: identifier, deletedItems: deleted, dryRun: dryRun)
    }
}
