import Foundation
import MacCleanerCore
import os.log

private let logger = Logger(subsystem: "com.maccleaner.app", category: "Scan")

/// 判定扫描是否停滞：当前路径超过阈值没有变化。
/// 遍历线程被系统隐私授权弹窗阻塞时路径不再前进，界面据此提示用户查看弹窗。
struct ScanStallDetector: Equatable {
    static let threshold: TimeInterval = 20

    private let lastPath: String
    private let lastChange: Date

    init(now: Date) {
        self.init(lastPath: "", lastChange: now)
    }

    private init(lastPath: String, lastChange: Date) {
        self.lastPath = lastPath
        self.lastChange = lastChange
    }

    func observing(path: String, now: Date) -> ScanStallDetector {
        path == lastPath ? self : ScanStallDetector(lastPath: path, lastChange: now)
    }

    func isStalled(now: Date) -> Bool {
        now.timeIntervalSince(lastChange) >= Self.threshold
    }
}

@Observable
@MainActor
final class ScanViewModel {
    enum Phase: Equatable {
        case idle
        case scanning(completed: Int, total: Int)
        case done
        case failed(String)
    }

    static let standardModuleIDs: Set<ModuleIdentifier> = Set(
        ModuleIdentifier.allCases.filter { $0 != .largeFiles && $0 != .duplicateFiles }
    )

    var phase: Phase = .idle

    var isScanning: Bool {
        if case .scanning = phase { return true }
        return false
    }
    var selectedModuleIDs = standardModuleIDs
    var results: [ScanResult] = []
    var completedModules: [ModuleIdentifier] = []
    var totalDiscoveredSize: Int64 = 0
    var currentScanPath: String = ""
    /// 扫描路径长时间没有变化（常见原因：系统授权弹窗被其他窗口遮挡）。
    var isScanStalled = false

    /// 单模块大文件扫描进行中的实时状态；扫描结束/取消/重置时清空。
    var liveLargeFileItems: [CleanableItem] = []
    var liveLargeFileMatchCount = 0
    var liveLargeFileMatchedSize: Int64 = 0

    /// 仅当本次扫描只选中大文件模块时才启用实时预览。
    var isLargeFileScan: Bool {
        selectedModuleIDs == [.largeFiles]
    }

    private var scanTask: Task<Void, Never>?
    /// 路径轮询任务；`private(set)` 仅供测试观察取消状态。
    private(set) var pathPollTask: Task<Void, Never>?
    /// 每次 `startScan` 递增。回写前比对，避免旧扫描覆盖新扫描。
    private var scanGeneration: UInt64 = 0
    private let exclusions: any ExclusionManaging
    private let scanOverride: (() async throws -> [ScanResult])?

    init(
        exclusions: any ExclusionManaging = ExclusionManager.shared,
        scanOverride: (() async throws -> [ScanResult])? = nil
    ) {
        self.exclusions = exclusions
        self.scanOverride = scanOverride
    }

    var availableModules: [any CleanerModule] {
        ModuleRegistry.availableModules()
    }

    /// 首页“开始扫描”的固定范围。大文件与重复文件均有独立入口，
    /// 不能沿用上一次专项扫描留下的模块选择。
    func startStandardScan() {
        selectedModuleIDs = Self.standardModuleIDs
        startScan()
    }

    /// 大文件专项扫描，只运行大文件模块。
    func startLargeFileScan(minimumAllocatedSize: Int64) {
        selectedModuleIDs = [.largeFiles]
        startScan(largeFileMinimumAllocatedSize: minimumAllocatedSize)
    }

    func startScan(
        largeFileMinimumAllocatedSize: Int64 = LargeFileScannerModule.defaultMinimumAllocatedSize
    ) {
        scanTask?.cancel()
        stopPathPolling()
        scanGeneration &+= 1
        let generation = scanGeneration
        results = []
        clearLiveLargeFileResults()

        let moduleIDs = selectedModuleIDs
        totalDiscoveredSize = 0
        currentScanPath = ""
        completedModules = []
        ScanProgress.shared.reset()
        logger.notice("startScan()")

        // 定期从 ScanProgress 读取当前扫描路径
        isScanStalled = false
        let pollTask = Task {
            var stallDetector = ScanStallDetector(now: Date())
            while !Task.isCancelled {
                let path = ScanProgress.shared.currentPath
                if !path.isEmpty {
                    currentScanPath = path
                }
                let now = Date()
                stallDetector = stallDetector.observing(path: path, now: now)
                let stalled = stallDetector.isStalled(now: now)
                if stalled != isScanStalled {
                    isScanStalled = stalled
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        pathPollTask = pollTask

        scanTask = Task {
            if let scanOverride {
                phase = .scanning(completed: 0, total: 1)
                do {
                    let scanned = try await scanOverride()
                    await finishScan(scanned, generation: generation, pollTask: pollTask)
                } catch {
                    stopPathPolling(pollTask)
                    guard !Task.isCancelled, scanGeneration == generation else { return }
                    clearLiveLargeFileResults()
                    phase = .failed(error.localizedDescription)
                }
                return
            }

            let modules = ModuleRegistry.modules(
                for: Array(moduleIDs),
                largeFileMinimumAllocatedSize: largeFileMinimumAllocatedSize
            )
                .filter { $0.isAvailable() }

            guard !modules.isEmpty else {
                stopPathPolling(pollTask)
                phase = .failed("没有可用的清理模块")
                return
            }

            let total = modules.count
            phase = .scanning(completed: 0, total: total)
            logger.notice("scanning \(total) modules via coordinator")

            // 仅单模块大文件扫描接入实时快照处理器（已在核心层限频）
            let updateHandler: (@Sendable (LargeFileScanUpdate) -> Void)?
            if moduleIDs == [.largeFiles] {
                updateHandler = { [weak self] update in
                    Task { @MainActor [weak self] in
                        guard let self, self.scanGeneration == generation else { return }
                        guard case .scanning = self.phase else { return }
                        self.applyLargeFileUpdate(update)
                    }
                }
            } else {
                updateHandler = nil
            }

            // 统一扫描入口：共享 ScanContext，模块级有界并发。
            let coordinator = ScanCoordinator(
                modules: modules,
                onModuleFinished: { outcome in
                    if let error = outcome.error {
                        logger.error("\(outcome.module.displayName) error: \(error.localizedDescription)")
                    }
                    Task { @MainActor [weak self] in
                        guard let self, self.scanGeneration == generation, case .scanning = self.phase else { return }
                        self.phase = .scanning(completed: outcome.completedCount, total: outcome.totalCount)
                        if let result = outcome.result {
                            // 实时追加到 results，让 UI 能立即显示已完成模块
                            self.results.append(result)
                            self.completedModules.append(result.module)
                            self.totalDiscoveredSize = PhysicalSizeCalculator.uniqueAllocatedBytes(
                                in: self.results.flatMap(\.items)
                            )
                        }
                    }
                },
                onLargeFileUpdate: updateHandler
            )

            let scanned: [ScanResult]
            do {
                scanned = try await coordinator.scan()
            } catch {
                // 无论是否已取消，失败路径都必须停掉轮询，避免泄漏永久任务。
                stopPathPolling(pollTask)
                guard !Task.isCancelled, scanGeneration == generation else { return }
                clearLiveLargeFileResults()
                phase = .failed(error.localizedDescription)
                return
            }

            await finishScan(scanned, generation: generation, pollTask: pollTask)
        }
    }

    /// 排除过滤结束后再核对代号和取消。不一致就丢弃，不改当前扫描的状态。
    private func finishScan(
        _ scanned: [ScanResult],
        generation: UInt64,
        pollTask: Task<Void, Never>
    ) async {
        guard !Task.isCancelled, scanGeneration == generation else {
            stopPathPolling(pollTask)
            return
        }

        stopPathPolling(pollTask)
        currentScanPath = ""
        clearLiveLargeFileResults()

        let filter = ScanResultFilter(exclusionManager: exclusions)
        let filtered = await withTaskGroup(of: ScanResult.self) { group in
            for result in scanned {
                group.addTask {
                    let filteredResult = await filter.apply(to: result)
                    let excluded = result.items.count - filteredResult.items.count
                    if excluded > 0 {
                        logger.notice("\(result.module.displayName): excluded \(excluded) items by rules")
                    }
                    return filteredResult
                }
            }
            var collected: [ScanResult] = []
            for await result in group {
                collected.append(result)
            }
            return collected
        }

        guard !Task.isCancelled, scanGeneration == generation else { return }

        results = filtered
        totalDiscoveredSize = PhysicalSizeCalculator.uniqueAllocatedBytes(
            in: results.flatMap(\.items)
        )
        let order = ModuleIdentifier.allCases
        results.sort { a, b in
            (order.firstIndex(of: a.module) ?? 0) < (order.firstIndex(of: b.module) ?? 0)
        }
        phase = .done
        logger.notice("scan complete: \(self.results.count) results")
    }

    func cancel() {
        scanTask?.cancel()
        stopPathPolling()
        clearLiveLargeFileResults()
        selectedModuleIDs = Self.standardModuleIDs
        phase = .idle
    }

    func reset() {
        scanTask?.cancel()
        stopPathPolling()
        results = []
        completedModules = []
        totalDiscoveredSize = 0
        currentScanPath = ""
        clearLiveLargeFileResults()
        selectedModuleIDs = Self.standardModuleIDs
        phase = .idle
    }

    /// 取消当前路径轮询任务并清空引用。
    private func stopPathPolling() {
        pathPollTask?.cancel()
        pathPollTask = nil
        isScanStalled = false
    }

    /// 只取消本次扫描自己的轮询任务；若引用已被下一次扫描替换则不动，
    /// 避免旧扫描任务的收尾误取消新扫描的轮询。
    private func stopPathPolling(_ task: Task<Void, Never>) {
        task.cancel()
        if pathPollTask == task {
            pathPollTask = nil
            isScanStalled = false
        }
    }

    /// 应用核心层已限频的实时快照；同步扫描页统计，但绝不写入正式 results。
    func applyLargeFileUpdate(_ update: LargeFileScanUpdate) {
        liveLargeFileItems = update.items
        liveLargeFileMatchCount = update.matchedFileCount
        liveLargeFileMatchedSize = update.matchedAllocatedSize
        totalDiscoveredSize = update.matchedAllocatedSize
    }

    private func clearLiveLargeFileResults() {
        liveLargeFileItems = []
        liveLargeFileMatchCount = 0
        liveLargeFileMatchedSize = 0
        totalDiscoveredSize = 0
    }
}
