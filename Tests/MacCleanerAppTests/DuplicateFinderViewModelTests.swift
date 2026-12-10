import Foundation
import Testing
import MacCleanerCore
@testable import DevClean

@MainActor
@Suite("Duplicate finder view model")
struct DuplicateFinderViewModelTests {
    /// 在临时目录构造一组内容相同的重复文件 + 一个不同文件
    private func makeFixture() throws -> (root: String, module: DuplicateFilesModule) {
        let root = NSTemporaryDirectory().appending("dup-vm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        let content = Data(repeating: 0xAB, count: 2048)
        try content.write(to: URL(fileURLWithPath: (root as NSString).appendingPathComponent("a.bin")))
        try content.write(to: URL(fileURLWithPath: (root as NSString).appendingPathComponent("b.bin")))
        try Data(repeating: 0xCD, count: 2048)
            .write(to: URL(fileURLWithPath: (root as NSString).appendingPathComponent("c.bin")))
        let module = DuplicateFilesModule(scanRoot: root, minSize: 1)
        return (root, module)
    }

    @Test("扫描后组内默认不选中，没有任何待删项")
    func noDeletionPlanByDefault() async throws {
        let (root, module) = try makeFixture()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let viewModel = DuplicateFinderViewModel(module: module)

        await viewModel.performScanForTesting()

        #expect(viewModel.groups.count == 1)
        #expect(viewModel.keptFiles.isEmpty, "扫描后不得有默认保留选择")
        #expect(viewModel.itemsToDelete.isEmpty, "默认不得产生任何待删项")
    }

    @Test("显式选择保留文件后，其余项携带扫描身份进入待删列表")
    func explicitKeepProducesIdentifiedItems() async throws {
        let (root, module) = try makeFixture()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let viewModel = DuplicateFinderViewModel(module: module)
        await viewModel.performScanForTesting()

        let group = try #require(viewModel.groups.first)
        let keep = try #require(group.files.first)
        viewModel.keptFiles[group.id] = keep.id

        let items = viewModel.itemsToDelete
        #expect(items.count == 1)
        #expect(items.first?.path != keep.path)
        #expect(items.first?.fileIdentity != nil, "待删项必须携带身份，否则 guard 会全部拒绝")
    }

    @Test("清理失败时展示原因并保留失败项")
    func cleanFailureIsSurfaced() async throws {
        let (root, module) = try makeFixture()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let viewModel = DuplicateFinderViewModel(module: module)
        await viewModel.performScanForTesting()

        let group = try #require(viewModel.groups.first)
        let keep = try #require(group.files.first)
        let victim = try #require(group.files.first { $0.id != keep.id })
        viewModel.keptFiles[group.id] = keep.id

        // 扫描后替换目标文件，使 guard 因身份变化拒绝删除
        try FileManager.default.removeItem(atPath: victim.path)
        try Data(repeating: 0xEF, count: 4096).write(to: URL(fileURLWithPath: victim.path))

        await viewModel.cleanForTesting()

        #expect(viewModel.lastCleanError != nil, "清理失败必须展示原因")
        #expect(viewModel.groups.first?.files.contains { $0.path == victim.path } == true,
                "失败项应保留在列表中")
    }

    @Test("指定目录为空时不生成删除计划，并请求选择目录")
    func emptyPreferredDirectoryLeavesKeptFilesEmpty() async throws {
        let (root, module) = try makeFixture()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let viewModel = DuplicateFinderViewModel(module: module)
        await viewModel.performScanForTesting()

        viewModel.preferredDirectory = ""
        viewModel.applyStrategy(.keepInDirectory)

        #expect(viewModel.keptFiles.isEmpty)
        #expect(viewModel.itemsToDelete.isEmpty)
        #expect(viewModel.wantsDirectoryPicker)
    }

    @Test("指定目录按路径边界保留；目录外的组没有待删项")
    func directoryStrategySkipsGroupsOutsideTheDirectory() {
        let inside = DuplicateFile(path: "/a/Doc/x", size: 10, modifiedDate: Date(timeIntervalSince1970: 1))
        let sibling = DuplicateFile(path: "/a/Documents-old/x", size: 10, modifiedDate: Date(timeIntervalSince1970: 2))
        let elsewhereA = DuplicateFile(path: "/tmp/a", size: 10, modifiedDate: Date(timeIntervalSince1970: 1))
        let elsewhereB = DuplicateFile(path: "/tmp/b", size: 10, modifiedDate: Date(timeIntervalSince1970: 2))
        let matched = DuplicateGroup(id: "matched", fileSize: 10, files: [sibling, inside])
        let unmatched = DuplicateGroup(id: "unmatched", fileSize: 10, files: [elsewhereA, elsewhereB])
        let viewModel = DuplicateFinderViewModel()
        viewModel.groups = [matched, unmatched]
        viewModel.preferredDirectory = "/a/Doc"

        viewModel.applyStrategy(.keepInDirectory)

        #expect(viewModel.keptFiles[matched.id] == inside.id)
        #expect(viewModel.keptFiles[unmatched.id] == nil)
        #expect(Set(viewModel.itemsToDelete.map(\.path)) == [sibling.path])
    }

    @Test("默认不高亮保留策略，清除选择会丢掉已选项")
    func strategyStartsUnsetAndCanBeCleared() {
        let viewModel = DuplicateFinderViewModel()
        #expect(viewModel.selectedStrategy == nil)
        let file = DuplicateFile(path: "/tmp/a", size: 10, modifiedDate: Date(timeIntervalSince1970: 1))
        let other = DuplicateFile(path: "/tmp/b", size: 10, modifiedDate: Date(timeIntervalSince1970: 2))
        let group = DuplicateGroup(id: "g", fileSize: 10, files: [file, other])
        viewModel.groups = [group]
        viewModel.applyStrategy(.keepNewest)
        #expect(viewModel.selectedStrategy == .keepNewest)
        #expect(!viewModel.keptFiles.isEmpty)
        viewModel.clearSelection()
        #expect(viewModel.selectedStrategy == nil)
        #expect(viewModel.keptFiles.isEmpty)
        #expect(viewModel.itemsToDelete.isEmpty)
    }

    @Test("提高最小大小后扫描不到夹具里的小文件")
    func minimumSizeFiltersTheScan() async throws {
        let (root, module) = try makeFixture()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let viewModel = DuplicateFinderViewModel(module: module)
        viewModel.minimumFileSize = 10_000_000
        await viewModel.performScanForTesting()
        #expect(viewModel.groups.isEmpty)
        #expect(viewModel.scanStage == DuplicateFilesModule.confirmingStage)
    }

    @Test("清理抛错时留在结果页，不显示成扫描失败")
    func cleanupErrorStaysOnResults() async throws {
        let viewModel = DuplicateFinderViewModel(exclusions: BlockingDuplicateExclusions())
        let file = DuplicateFile(path: "/tmp/a", size: 10, modifiedDate: Date(timeIntervalSince1970: 1))
        let other = DuplicateFile(path: "/tmp/b", size: 10, modifiedDate: Date(timeIntervalSince1970: 2))
        viewModel.groups = [
            DuplicateGroup(id: "g", fileSize: 10, files: [file, other])
        ]
        viewModel.keptFiles["g"] = file.id
        await viewModel.cleanForTesting()
        if case .failed = viewModel.phase {
            Issue.record("清理失败不应进入扫描失败状态")
        }
        guard case .done = viewModel.phase else { return }
        #expect(viewModel.lastCleanError == "规则文件损坏")
    }

    @Test("清理成功后记录处理的字节")
    func cleanupReportsHandledBytes() async throws {
        let root = NSTemporaryDirectory().appending("dup-bytes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let content = Data(repeating: 0xAB, count: 2048)
        try content.write(to: URL(fileURLWithPath: (root as NSString).appendingPathComponent("a.bin")))
        try content.write(to: URL(fileURLWithPath: (root as NSString).appendingPathComponent("b.bin")))
        let module = DuplicateFilesModule(
            scanRoot: root,
            minSize: 1,
            deleter: Deleter(policyCatalog: DiskVisualizationDeletionPolicy(scanRoot: root, home: "/Users/nobody"))
        )
        let viewModel = DuplicateFinderViewModel(module: module)
        await viewModel.performScanForTesting()
        let group = try #require(viewModel.groups.first)
        viewModel.keptFiles[group.id] = group.files[0].id
        await viewModel.cleanForTesting()
        #expect((viewModel.lastCleanupBytes ?? 0) > 0)
        guard case .done = viewModel.phase else {
            Issue.record("清理结束后应回到结果")
            return
        }
    }
}

private struct BlockingDuplicateExclusions: ExclusionManaging {
    func applyExclusions(to items: [CleanableItem], module: ModuleIdentifier) async -> [CleanableItem] {
        items
    }

    func cleanupBlockedMessage() async -> String? { "规则文件损坏" }
}
