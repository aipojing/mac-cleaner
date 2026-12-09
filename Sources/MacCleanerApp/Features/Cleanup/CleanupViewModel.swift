import Foundation
import MacCleanerCore

/// 清理完成后的验证报告
struct CleanupSummary: Equatable {
    let dryRun: Bool
    let expectedSize: Int64
    let actualFreed: Int64
    /// 移到废纸篓的大小（磁盘空间未真正释放）
    let trashedSize: Int64
    let successCount: Int
    let failureCount: Int
    let failedItems: [FailedItem]
    let hasPermissionIssues: Bool
    /// 模块报告的补充说明（例如容器虚拟机磁盘清理前后的宿主机占用）。
    let notes: [String]
    let freedIsEstimated: Bool

    var discrepancy: Int64 { expectedSize - actualFreed - trashedSize }
    var hasDiscrepancy: Bool { !dryRun && discrepancy != 0 && !failedItems.isEmpty }
    var hasTrashedItems: Bool { trashedSize > 0 }

    /// 按失败原因分组
    var failuresByReason: [FailureReason: [FailedItem]] {
        Dictionary(grouping: failedItems, by: \.reason)
    }

    var completionTitle: String { dryRun ? "预览完成" : "清理完成" }
    var primarySizeLabel: String {
        CleanupAccountingCopy.primaryLabel(dryRun: dryRun, freedIsEstimated: freedIsEstimated)
    }
    var accountingNote: String { CleanupAccountingCopy.basisNote }

    init(reports: [CleanupReport], dryRun: Bool) {
        let facts = CleanupRunFacts(reports: reports, dryRun: dryRun)
        self.dryRun = facts.dryRun
        self.expectedSize = facts.expectedSize
        self.actualFreed = facts.actualFreed
        self.trashedSize = facts.trashedSize
        self.successCount = facts.successCount
        self.failureCount = facts.failureCount
        self.failedItems = facts.failedItems
        self.hasPermissionIssues = reports.contains { $0.hasPermissionFailures }
        self.notes = facts.notes
        self.freedIsEstimated = facts.freedIsEstimated
    }

    static func == (lhs: CleanupSummary, rhs: CleanupSummary) -> Bool {
        lhs.dryRun == rhs.dryRun
            && lhs.expectedSize == rhs.expectedSize
            && lhs.actualFreed == rhs.actualFreed
            && lhs.trashedSize == rhs.trashedSize
            && lhs.successCount == rhs.successCount
            && lhs.failureCount == rhs.failureCount
            && lhs.hasPermissionIssues == rhs.hasPermissionIssues
            && lhs.notes == rhs.notes
            && lhs.freedIsEstimated == rhs.freedIsEstimated
    }
}

enum CleanupFailurePresentation {
    static func icon(for reason: FailureReason) -> String {
        switch reason {
        case .permissionDenied: return "lock.fill"
        case .fileInUse: return "person.fill"
        case .notFound: return "questionmark.circle"
        case .diskFull: return "externaldrive.fill"
        case .unsafeTarget, .identityChanged, .identityUnavailable, .contentModified:
            return "shield.slash.fill"
        case .stagingFailed: return "shippingbox.fill"
        case .recoveryRequired: return "lifepreserver.fill"
        case .appNotRemoved: return "nosign"
        case .unknown: return "exclamationmark.circle"
        }
    }
}

struct CleanupFailureDetailsPresentation {
    struct Detail {
        let item: FailedItem
        var finderRevealPath: String? { item.recoveryPath }
        /// 原因分类之外的具体错误。空白时不显示。
        var specificError: String? {
            let text = item.error.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
    }

    let visibleDetails: [Detail]
    let hiddenOrdinaryCount: Int

    init(items: [FailedItem]) {
        var visibleDetails: [Detail] = []
        var visibleOrdinaryCount = 0
        var hiddenOrdinaryCount = 0

        for item in items {
            if item.recoveryPath != nil || visibleOrdinaryCount < 20 {
                visibleDetails.append(Detail(item: item))
                if item.recoveryPath == nil {
                    visibleOrdinaryCount += 1
                }
            } else {
                hiddenOrdinaryCount += 1
            }
        }

        self.visibleDetails = visibleDetails
        self.hiddenOrdinaryCount = hiddenOrdinaryCount
    }
}

@Observable
@MainActor
final class CleanupViewModel {
    enum State: Equatable {
        case idle
        case cleaning(progress: Double, current: String)
        case done(summary: CleanupSummary)
        case failed(String)

        static func == (lhs: State, rhs: State) -> Bool {
            switch (lhs, rhs) {
            case (.idle, .idle): return true
            case let (.cleaning(lp, lc), .cleaning(rp, rc)): return lp == rp && lc == rc
            case let (.done(ls), .done(rs)): return ls == rs
            case let (.failed(l), .failed(r)): return l == r
            default: return false
            }
        }
    }

    var state: State = .idle
    /// 最近一次完成的模块报告。结果页据此去掉已成功清理的条目。
    private(set) var completedReports: [CleanupReport] = []
    /// 试运行时每个条目的处理说明。
    private(set) var previewLines: [CleanupPreviewLine] = []
    /// 已处理条目数对应的进度，供测试核对 0.25、0.5、0.75、1。
    private(set) var progressSamples: [Double] = []
    /// 同步观察已处理条目数。测试在第 3 条时调用 `stop()`。
    var onProcessedCount: (@MainActor (Int) -> Void)?
    private let history: CleanupHistoryStore
    private let exclusions: any ExclusionManaging
    private var cleanTask: Task<Void, Never>?
    private var stopRequested = false

    init(
        history: CleanupHistoryStore = .shared,
        exclusions: any ExclusionManaging = ExclusionManager.shared
    ) {
        self.history = history
        self.exclusions = exclusions
    }

    func clean(items: [CleanableItem], dryRun: Bool = false) {
        guard !items.isEmpty else { return }
        cleanTask?.cancel()
        state = .cleaning(progress: 0, current: "")
        let modules = ModuleRegistry.allModules()
        cleanTask = Task {
            await runClean(items: items, dryRun: dryRun, modules: modules)
        }
    }

    /// 停止在条目之间生效。当前条目由执行器收尾，尚未开始的条目标为未执行。
    func stop() {
        stopRequested = true
        CleanupInterrupt.shared.interrupt()
    }

    /// 测试可等待的清理入口。规则文件不可用时进入 `.failed` 且不写历史。
    /// 模块抛错或缺失时记为该模块的失败项并继续，结束后进入完成态并写一次历史。
    func runClean(
        items: [CleanableItem],
        dryRun: Bool,
        modules: [any CleanerModule]
    ) async {
        stopRequested = false
        CleanupInterrupt.shared.reset()
        progressSamples = []
        previewLines = []
        defer { CleanupInterrupt.shared.reset() }

        let prepared: ModuleCleanupBatch.CleanupPreparation
        do {
            prepared = try await ModuleCleanupBatch.prepare(items: items, exclusions: exclusions)
        } catch {
            state = .failed(error.localizedDescription)
            return
        }
        let reports = await cleanEntries(
            items: items,
            prepared: prepared,
            dryRun: dryRun,
            modules: modules
        )
        if dryRun {
            previewLines = CleanupPreviewLine.make(items: items, reports: reports)
        }
        await history.record(reports: reports, dryRun: dryRun)
        completedReports = reports
        state = .done(summary: CleanupSummary(reports: reports, dryRun: dryRun))
    }

    func reset() {
        cleanTask?.cancel()
        cleanTask = nil
        stopRequested = false
        CleanupInterrupt.shared.reset()
        state = .idle
        completedReports = []
        previewLines = []
        progressSamples = []
    }

    private func cleanEntries(
        items: [CleanableItem],
        prepared: ModuleCleanupBatch.CleanupPreparation,
        dryRun: Bool,
        modules: [any CleanerModule]
    ) async -> [CleanupReport] {
        let work = ModuleCleanupBatch.entries(items: prepared.items, modules: modules)
        var reports = ModuleCleanupBatch.excludedReports(for: prepared.excluded, dryRun: dryRun)
        let total = max(prepared.items.count, 1)
        let counter = CleanupProgressCounter()
        let report: @Sendable (String, Int, Int) -> Void = { name, _, _ in
            let processed = counter.next()
            let fraction = Double(processed) / Double(total)
            // 模块的 clean 会离开主线程。停止必须在回调返回前生效，
            // 否则下一条目已经开始。主线程空闲时同步切回去。
            let apply = {
                MainActor.assumeIsolated {
                    self.noteProgress(fraction, name: name, processed: processed)
                }
            }
            if Thread.isMainThread {
                apply()
            } else {
                DispatchQueue.main.sync(execute: apply)
            }
        }
        await CleanupItemProgress.$current.withValue(report) {
            for entry in work {
                if stopRequested || CleanupInterrupt.shared.isInterrupted {
                    reports.append(Self.notStarted(entry, dryRun: dryRun))
                    continue
                }
                let result = await entry.execute(dryRun: dryRun)
                reports.append(result.report)
            }
        }
        return reports
    }

    private func noteProgress(_ fraction: Double, name: String, processed: Int) {
        progressSamples.append(fraction)
        state = .cleaning(progress: fraction, current: name)
        onProcessedCount?(processed)
    }

    private static func notStarted(
        _ entry: ModuleCleanupBatch.Entry,
        dryRun: Bool
    ) -> CleanupReport {
        CleanupReport(
            module: entry.identifier,
            failedItems: entry.items.map {
                FailedItem(
                    path: $0.path,
                    error: "清理已中断，此项未开始",
                    reason: .unknown,
                    expectedSize: $0.size
                )
            },
            dryRun: dryRun
        )
    }
}

struct CleanupPreviewLine: Identifiable, Equatable {
    let path: String
    let message: String
    var id: String { path }

    static func make(items: [CleanableItem], reports: [CleanupReport]) -> [CleanupPreviewLine] {
        let failures = Dictionary(reports.flatMap(\.failedItems).map { ($0.path, $0.error) }, uniquingKeysWith: { first, _ in first })
        let handled = Set(reports.flatMap(\.deletedItems).map(\.path))
        return items.map { item in
            if let error = failures[item.path] {
                return CleanupPreviewLine(path: item.path, message: "不会处理：\(error)")
            }
            if handled.contains(item.path) {
                return CleanupPreviewLine(
                    path: item.path,
                    message: "将\(CleanupDispositionCatalog.disposition(of: item).title)"
                )
            }
            return CleanupPreviewLine(path: item.path, message: "未执行")
        }
    }
}

private final class CleanupProgressCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}
