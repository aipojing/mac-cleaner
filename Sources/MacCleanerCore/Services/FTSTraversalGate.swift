import Foundation

/// 进程内所有 `fts_open` 遍历共用的并发边界。
///
/// 调用方只负责在遍历外包一层许可，避免各模块各自限流后叠加放大磁盘 IO。
/// 上限固定为保守的 2，与文件任务并发解耦，避免模块并发与目录大小计算
/// 共同放大元数据读取压力。
///
/// 所有遍历操作都提交到同一个专用阻塞执行器。async 调用方等待时会挂起；
/// 遗留同步调用方仍会阻塞当前线程，直到专用 worker 完成操作。
enum FTSTraversalGate {
    static let maximumConcurrentTraversals = FileTraversalExecutor.shared.maxConcurrentJobs

    static let tracker = FileTraversalExecutor.shared.tracker

    static var pendingWaiterCount: Int { FileTraversalExecutor.shared.pendingJobCount }

    @discardableResult
    static func withPermit<T: Sendable>(
        _ operation: @escaping @Sendable (TraversalCancellationToken) throws -> T
    ) async throws -> T {
        try await FileTraversalExecutor.shared.run(operation)
    }

    /// 迁移期兼容无 token 的遍历调用点；Task 2 会逐一改为显式观察 token。
    @discardableResult
    static func withPermit<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withPermit { _ in try operation() }
    }

    @discardableResult
    static func withPermitBlocking<T: Sendable>(
        _ operation: @escaping @Sendable () -> T
    ) -> T {
        try! FileTraversalExecutor.shared.runBlocking { _ in operation() }
    }

    @discardableResult
    static func withPermitBlocking<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) throws -> T {
        try FileTraversalExecutor.shared.runBlocking { _ in try operation() }
    }

    @discardableResult
    static func withPermitBlocking<T: Sendable>(
        _ operation: @escaping @Sendable (TraversalCancellationToken) throws -> T
    ) throws -> T {
        try FileTraversalExecutor.shared.runBlocking(operation)
    }
}

struct FTSConcurrencySnapshot: Sendable {
    let current: Int
    let peak: Int
    let totalEntries: Int
}

/// 轻量并发探针，用于验证所有 fts 入口都经过统一 gate。
final class FTSConcurrencyTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var currentValue = 0
    private var peakValue = 0
    private var totalEntriesValue = 0

    var peak: Int { snapshot().peak }

    func enter() {
        lock.lock()
        currentValue += 1
        totalEntriesValue += 1
        peakValue = max(peakValue, currentValue)
        lock.unlock()
    }

    func exit() {
        lock.lock()
        currentValue -= 1
        lock.unlock()
    }

    func reset() {
        lock.lock()
        // 测试可能与其他套件并行；不能把仍在运行的遍历从峰值中抹掉。
        peakValue = currentValue
        lock.unlock()
    }

    func snapshot() -> FTSConcurrencySnapshot {
        lock.lock()
        defer { lock.unlock() }
        return FTSConcurrencySnapshot(
            current: currentValue,
            peak: peakValue,
            totalEntries: totalEntriesValue
        )
    }
}
