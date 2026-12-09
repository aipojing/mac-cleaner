import Foundation
import MacCleanerCore
import Testing
@testable import DevClean

@MainActor
@Suite("排除规则界面")
struct ExclusionRulesTests {
    @Test("新增永久保留后再次过滤不再包含该路径")
    func addingPermanentKeepRemovesPathOnNextFilter() async throws {
        let manager = try tempManager()
        let model = ExclusionRulesViewModel(manager: manager)
        let kept = exclusionItem(path: "/tmp/exclusion-ui/keep")
        let other = exclusionItem(path: "/tmp/exclusion-ui/other")
        try await model.add(.permanentKeep(path: kept.path, label: "保留"))

        let filtered = await model.filtered([kept, other], module: .applicationCaches)
        #expect(filtered.map(\.path) == [other.path])
    }

    @Test("以后忽略此项会从结果中移除并写入规则")
    func ignoreItemDropsItAndStoresRule() async throws {
        let manager = try tempManager()
        let target = exclusionItem(
            path: "/tmp/exclusion-ui/target",
            size: 40,
            identity: FileIdentity(device: 1, inode: 9, kind: .regularFile)
        )
        let other = exclusionItem(path: "/tmp/exclusion-ui/stay", size: 10)
        let viewModel = ResultsViewModel(
            results: [ScanResult(module: .applicationCaches, items: [target, other])],
            aiService: RecordingAIService()
        )
        viewModel.toggleItem(target)
        #expect(viewModel.selectedCount == 1)
        #expect(viewModel.totalSelectedSize == 40)

        try await viewModel.ignoreItem(target, using: manager)

        #expect(viewModel.allItems.map(\.path) == [other.path])
        #expect(viewModel.selectedCount == 0)
        #expect(viewModel.totalSelectedSize == 0)
        let rules = await manager.rules
        #expect(rules.count == 1)
        #expect(rules[0].type == .permanentKeep)
        #expect(rules[0].pattern == target.path)
    }

    @Test("停用规则后下次过滤会重新出现")
    func disablingRuleRestoresItem() async throws {
        let manager = try tempManager()
        let model = ExclusionRulesViewModel(manager: manager)
        let kept = exclusionItem(path: "/tmp/exclusion-ui/hidden")
        try await model.add(.permanentKeep(path: kept.path, label: "暂时隐藏"))
        let hidden = await model.filtered([kept], module: .applicationCaches)
        #expect(hidden.isEmpty)

        let ruleID = try #require(model.rules.first?.id)
        try await model.setEnabled(false, id: ruleID)
        let shown = await model.filtered([kept], module: .applicationCaches)
        #expect(shown.map(\.path) == [kept.path])
    }

    @Test("规则损坏时可以重置为空，备份仍然保留")
    func resetClearsCorruptStoreAndKeepsBackup() async throws {
        let directory = NSTemporaryDirectory() + "exclusion-ui-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let store = directory + "/exclusions.json"
        let original = Data("{ not-json".utf8)
        try original.write(to: URL(fileURLWithPath: store))

        let manager = ExclusionManager(storePath: store)
        let model = ExclusionRulesViewModel(manager: manager)
        await model.reload()
        #expect(model.isUnavailable)
        #expect(model.unavailableMessage?.contains("损坏") == true)

        let backups = try FileManager.default.contentsOfDirectory(atPath: directory)
            .filter { $0.contains(".corrupt-") }
        let backupName = try #require(backups.first)
        let backup = directory + "/" + backupName

        try await model.resetToEmpty()
        #expect(!model.isUnavailable)
        #expect(try Data(contentsOf: URL(fileURLWithPath: backup)) == original)
        #expect(await manager.cleanupBlockedMessage() == nil)
        #expect(await manager.rules.isEmpty)
    }

    private func tempManager() throws -> ExclusionManager {
        let store = NSTemporaryDirectory() + "exclusion-ui-\(UUID().uuidString).json"
        return ExclusionManager(storePath: store)
    }
}

private func exclusionItem(
    path: String,
    size: Int64 = 8,
    identity: FileIdentity? = nil
) -> CleanableItem {
    CleanableItem(
        path: path,
        displayName: (path as NSString).lastPathComponent,
        size: size,
        category: .applicationCaches,
        fileIdentity: identity
    )
}
