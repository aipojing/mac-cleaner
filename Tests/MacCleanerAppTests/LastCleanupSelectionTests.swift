import Foundation
import MacCleanerCore
import Testing
@testable import DevClean

@MainActor
@Suite("上次清理勾选")
struct LastCleanupSelectionTests {
    @Test("新结果页勾选上次清理过的路径，同模块的其他路径不勾")
    func restoresRecordedPathsInModule() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let a = item(path: "/x/a", module: .developerCaches, inode: 1)
        let b = item(path: "/x/b", module: .developerCaches, inode: 2)
        let c = item(path: "/x/c", module: .developerCaches, inode: 3)
        harness.store.record(items: [a, b], dryRun: false, defaults: harness.defaults)

        let viewModel = viewModel(items: [a, b, c], store: harness.store)
        #expect(viewModel.isSelected(a))
        #expect(viewModel.isSelected(b))
        #expect(!viewModel.isSelected(c))
        #expect(viewModel.restoredSelectionCount == 2)
        #expect(LastSelectionBanner.text(count: 2) == "已按上次清理恢复 2 项勾选")
    }

    @Test("记录里已经不存在的路径不报错，已选数只算实际条目")
    func missingRecordedPathDoesNotFail() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let present = item(path: "/x/a", module: .developerCaches, inode: 1)
        let missing = item(path: "/x/missing", module: .developerCaches, inode: 2)
        harness.store.record(items: [present, missing], dryRun: false, defaults: harness.defaults)

        let viewModel = viewModel(items: [present], store: harness.store)
        #expect(viewModel.selectedCount == 1)
        #expect(viewModel.isSelected(present))
    }

    @Test("受限条目即使上次清理过也不自动勾选")
    func restrictedItemIsNotRestored() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let disk = item(
            path: "/x/disk.img",
            module: .largeFiles,
            inode: 4,
            tags: ["vm-disk"],
            kind: .regularFile
        )
        let cache = item(path: "/x/cache", module: .developerCaches, inode: 5)
        harness.store.record(items: [disk, cache], dryRun: false, defaults: harness.defaults)

        let viewModel = ResultsViewModel(
            results: [
                ScanResult(module: .largeFiles, items: [disk]),
                ScanResult(module: .developerCaches, items: [cache]),
            ],
            aiService: RecordingAIService(),
            lastSelection: harness.store
        )
        #expect(!viewModel.isSelected(disk))
        #expect(viewModel.isSelected(cache))
        #expect(viewModel.restoredSelectionCount == 1)
    }

    @Test("按模块替换记录，未清理的模块保留")
    func recordingReplacesOnlyTheCleanedModule() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let a1 = item(path: "/x/a", module: .developerCaches, inode: 1)
        let a2 = item(path: "/x/a2", module: .developerCaches, inode: 2)
        let b = item(path: "/y/b", module: .systemLogs, inode: 3)
        harness.store.record(items: [a1], dryRun: false, defaults: harness.defaults)
        harness.store.record(items: [b], dryRun: false, defaults: harness.defaults)
        let afterB = try #require(harness.store.load())
        #expect(afterB.pathsByModule[.developerCaches] == ["/x/a"])
        #expect(afterB.pathsByModule[.systemLogs] == ["/y/b"])

        harness.store.record(items: [a2], dryRun: false, defaults: harness.defaults)
        let afterA = try #require(harness.store.load())
        #expect(afterA.pathsByModule[.developerCaches] == ["/x/a2"])
        #expect(afterA.pathsByModule[.systemLogs] == ["/y/b"])
    }

    @Test("试运行不改变记录文件")
    func dryRunLeavesTheFileUntouched() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let original = item(path: "/x/a", module: .developerCaches, inode: 1)
        let preview = item(path: "/x/preview", module: .developerCaches, inode: 2)
        harness.store.record(items: [original], dryRun: false, defaults: harness.defaults)
        let before = try Data(contentsOf: harness.store.fileURL)

        harness.store.record(items: [preview], dryRun: true, defaults: harness.defaults)
        #expect(try Data(contentsOf: harness.store.fileURL) == before)
    }

    @Test("关闭开关后删除记录，下次结果页没有自动勾选")
    func disablingPreferenceDeletesTheRecord() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let cached = item(path: "/x/a", module: .developerCaches, inode: 1)
        harness.store.record(items: [cached], dryRun: false, defaults: harness.defaults)
        LastCleanupSelectionPreference.setEnabled(false, in: harness.defaults, store: harness.store)
        #expect(!FileManager.default.fileExists(atPath: harness.store.fileURL.path))

        harness.store.record(items: [cached], dryRun: false, defaults: harness.defaults)
        #expect(!FileManager.default.fileExists(atPath: harness.store.fileURL.path))
        let viewModel = viewModel(items: [cached], store: harness.store)
        #expect(viewModel.selectedCount == 0)
        #expect(viewModel.restoredSelectionCount == 0)
    }

    @Test("记录文件损坏时结果页正常建立且没有自动勾选")
    func corruptFileRestoresNothing() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        try Data("not json".utf8).write(to: harness.store.fileURL)
        let cached = item(path: "/x/a", module: .developerCaches, inode: 1)
        let viewModel = viewModel(items: [cached], store: harness.store)
        #expect(viewModel.selectedCount == 0)
        #expect(viewModel.restoredSelectionCount == 0)
        #expect(harness.store.load() == nil)
    }

    @Test("自动勾选的已选大小与手动勾选同一批条目相同")
    func restoredSizesMatchManualSelection() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let a = item(path: "/x/a", module: .developerCaches, inode: 1, size: 400)
        let b = item(path: "/x/b", module: .developerCaches, inode: 2, size: 250)
        harness.store.record(items: [a, b], dryRun: false, defaults: harness.defaults)

        let restored = viewModel(items: [a, b], store: harness.store)
        let manual = viewModel(items: [a, b], store: nil)
        manual.toggleItem(a)
        manual.toggleItem(b)
        #expect(restored.totalSelectedSize == manual.totalSelectedSize)
        #expect(restored.selectedSize(for: .developerCaches) == manual.selectedSize(for: .developerCaches))
        #expect(restored.totalSelectedSize == manual.selectedSize(for: .developerCaches))
    }

    @Test("写入失败只记日志，不把错误抛给调用方")
    func writeFailureIsLoggedAndDoesNotThrow() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let blocker = harness.directory.appendingPathComponent("not-a-directory")
        try Data("x".utf8).write(to: blocker)
        let store = LastCleanupSelectionStore(fileURL: blocker.appendingPathComponent("last-selection.json"))
        let cached = item(path: "/x/a", module: .developerCaches, inode: 1)
        store.record(items: [cached], dryRun: false, defaults: harness.defaults)
        #expect(!FileManager.default.fileExists(atPath: store.fileURL.path))
    }

    private func viewModel(
        items: [CleanableItem],
        store: LastCleanupSelectionStore?
    ) -> ResultsViewModel {
        ResultsViewModel(
            results: [ScanResult(module: items[0].category, items: items)],
            aiService: RecordingAIService(),
            lastSelection: store
        )
    }

    private func item(
        path: String,
        module: ModuleIdentifier,
        inode: UInt64,
        tags: [String] = ["cache"],
        size: Int64 = 100,
        kind: FileObjectKind = .directory
    ) -> CleanableItem {
        CleanableItem.appFixture(
            path: path,
            size: size,
            category: module,
            evidenceTags: tags,
            fileIdentity: FileIdentity(device: 1, inode: inode, kind: kind)
        )
    }
}

private struct Harness {
    let directory: URL
    let store: LastCleanupSelectionStore
    let defaults: UserDefaults
    let suiteName: String

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("last-selection-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = LastCleanupSelectionStore(fileURL: directory.appendingPathComponent("last-selection.json"))
        suiteName = "LastCleanupSelectionTests.\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.set(true, forKey: LastCleanupSelectionPreference.storageKey)
    }

    func cleanup() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }
}
