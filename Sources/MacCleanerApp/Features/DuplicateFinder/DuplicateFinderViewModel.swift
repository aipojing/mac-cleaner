import Foundation
import MacCleanerCore

@Observable
@MainActor
final class DuplicateFinderViewModel {
    enum Phase {
        case idle
        case scanning
        case done
        case cleaning
        case failed(String)
    }

    var phase: Phase = .idle
    var groups: [DuplicateGroup] = []
    /// groupID → 用户显式选择要保留的 fileID。扫描后为空：
    /// 组内默认不选中，没有任何删除计划，直到用户点选保留文件或应用策略。
    var keptFiles: [String: UUID] = [:]
    /// nil 表示还没有应用策略，界面不高亮任何一项。
    var selectedStrategy: DuplicateRetentionStrategy?
    var preferredDirectory: String = ""
    var scanDirectory: String
    var minimumFileSize: Int64
    /// 当前扫描阶段。取消或结束后保留最后一次上报。
    var scanStage = ""
    /// 选择“指定目录”时目录仍为空。界面据此弹出目录选择。
    var wantsDirectoryPicker = false
    /// 最近一次清理的失败摘要（成功或尚未清理时为 nil）
    var lastCleanError: String?
    /// 最近一次清理实际处理的字节（废纸篓按预计大小，永久删除按实测）。
    var lastCleanupBytes: Int64?

    private var module: DuplicateFilesModule
    private let exclusions: (any ExclusionManaging)?
    private var activeScan: Task<ScanResult, Error>?
    private let stageLabel = DuplicateScanStageLabel()

    init(
        module: DuplicateFilesModule = DuplicateFilesModule(),
        exclusions: (any ExclusionManaging)? = nil
    ) {
        self.module = module
        self.exclusions = exclusions
        self.scanDirectory = module.scanRoot
        self.minimumFileSize = module.minSize
    }

    var totalWastedSpace: Int64 {
        groups.reduce(0) { $0 + $1.totalWastedSpace }
    }

    /// 待删除项：只统计用户已显式选择保留文件的组；
    /// 未做选择的组不产生任何待删项。
    var itemsToDelete: [CleanableItem] {
        groups.flatMap { group in
            guard let keepID = keptFiles[group.id] else { return [CleanableItem]() }
            return group.files
                .filter { $0.id != keepID }
                .map {
                    CleanableItem(
                        path: $0.path, displayName: $0.name, size: $0.size,
                        category: .duplicateFiles,
                        evidenceTags: ["duplicate-file", "content-hash"],
                        fileIdentity: $0.fileIdentity
                    )
                }
        }
    }

    var deletableSize: Int64 {
        itemsToDelete.reduce(0) { $0 + $1.size }
    }

    func startScan() {
        beginScan()
        Task { await performScan() }
    }

    func cancelScan() {
        activeScan?.cancel()
    }

    func clearSelection() {
        keptFiles = [:]
        selectedStrategy = nil
    }

    /// 测试入口：同步等待扫描完成
    func performScanForTesting() async {
        beginScan()
        await performScan()
    }

    private func beginScan() {
        phase = .scanning
        groups = []
        keptFiles = [:]
        selectedStrategy = nil
        lastCleanError = nil
        lastCleanupBytes = nil
        scanStage = DuplicateFilesModule.groupingStage
        if module.scanRoot != scanDirectory || module.minSize != minimumFileSize {
            module = DuplicateFilesModule(scanRoot: scanDirectory, minSize: minimumFileSize)
        }
    }

    private func performScan() async {
        var scanning = module
        let stages = stageLabel
        scanning.stageReporter = { stages.set($0) }
        module = scanning
        let task = Task.detached(priority: .userInitiated) {
            try await scanning.scan(context: ScanContext())
        }
        activeScan = task
        let poll = Task { await pollStages() }
        do {
            let result = try await task.value
            poll.cancel()
            scanStage = stages.current()
            groups = module.groups(from: result)
            phase = .done
        } catch is CancellationError {
            poll.cancel()
            scanStage = stages.current()
            phase = groups.isEmpty ? .idle : .done
        } catch {
            poll.cancel()
            phase = .failed(error.localizedDescription)
        }
    }

    private func pollStages() async {
        while !Task.isCancelled {
            scanStage = stageLabel.current()
            try? await Task.sleep(for: .milliseconds(120))
        }
    }

    /// 对所有组应用保留策略，更新 keptFiles。
    /// 指定目录为空时清空删除计划并请求选择目录。
    /// 某一组里没有文件位于该目录时，该组不写入 keptFiles，因此没有待删项。
    func applyStrategy(_ strategy: DuplicateRetentionStrategy) {
        selectedStrategy = strategy
        if strategy == .keepInDirectory, preferredDirectory.isEmpty {
            keptFiles = [:]
            wantsDirectoryPicker = true
            return
        }
        wantsDirectoryPicker = false
        var selection: [String: UUID] = [:]
        for group in groups {
            let directory = strategy == .keepInDirectory ? preferredDirectory : nil
            let toRemove = group.filesToRemove(strategy: strategy, preferredDirectory: directory)
            guard !toRemove.isEmpty else { continue }
            let removeIDs = Set(toRemove.map(\.id))
            if let keepFile = group.files.first(where: { !removeIDs.contains($0.id) }) {
                selection[group.id] = keepFile.id
            }
        }
        keptFiles = selection
    }

    func clean() {
        let items = itemsToDelete
        guard !items.isEmpty else { return }
        phase = .cleaning
        lastCleanError = nil

        Task { await performClean(items: items) }
    }

    /// 测试入口：同步等待清理完成
    func cleanForTesting() async {
        let items = itemsToDelete
        guard !items.isEmpty else { return }
        phase = .cleaning
        lastCleanError = nil
        await performClean(items: items)
    }

    private func performClean(items: [CleanableItem]) async {
        do {
            var targets = items
            if let exclusions {
                let prepared = try await ModuleCleanupBatch.prepare(items: items, exclusions: exclusions)
                targets = prepared.items
                if !prepared.excluded.isEmpty {
                    lastCleanError = "命中排除规则"
                }
            }
            guard !targets.isEmpty else {
                phase = .done
                return
            }
            let report = try await module.clean(items: targets, dryRun: false)

            // 从列表中移除已删除的文件，保留失败项供用户查看
            let deletedPaths = Set(report.deletedItems.map(\.path))
            groups = groups.compactMap { group in
                let remaining = group.files.filter { !deletedPaths.contains($0.path) }
                guard remaining.count >= 2 else { return nil }
                return DuplicateGroup(id: group.id, fileSize: group.fileSize, files: remaining)
            }
            let survivingGroupIDs = Set(groups.map(\.id))
            keptFiles = keptFiles.filter { survivingGroupIDs.contains($0.key) }

            if report.failureCount > 0 {
                let reasons = report.failedItems.prefix(3).map {
                    "\(($0.path as NSString).lastPathComponent)：\($0.error)"
                }.joined(separator: "；")
                lastCleanError = "\(report.failureCount) 项清理失败：\(reasons)"
            }
            let handled = report.actualFreed + report.trashedSize
            if report.successCount > 0 {
                lastCleanupBytes = handled
            }
            phase = .done
        } catch {
            lastCleanError = error.localizedDescription
            phase = .done
        }
    }
}

private final class DuplicateScanStageLabel: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ""

    func set(_ value: String) {
        lock.lock()
        self.value = value
        lock.unlock()
    }

    func current() -> String {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
