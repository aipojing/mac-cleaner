import Foundation

public final class TraversalCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    public var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    fileprivate func cancel() {
        lock.withLock { cancelled = true }
    }

    public func checkCancellation() throws {
        if isCancelled { throw CancellationError() }
    }
}

public struct FileTraversalDiagnostics: Sendable, Equatable {
    public let activeJobs: Int
    public let pendingJobs: Int
    public let peakConcurrentJobs: Int
    public let totalStartedJobs: Int

    public init(
        activeJobs: Int,
        pendingJobs: Int,
        peakConcurrentJobs: Int,
        totalStartedJobs: Int
    ) {
        self.activeJobs = activeJobs
        self.pendingJobs = pendingJobs
        self.peakConcurrentJobs = peakConcurrentJobs
        self.totalStartedJobs = totalStartedJobs
    }
}

public final class FileTraversalExecutor: @unchecked Sendable {
    /// 同时进行的遍历任务上限。M4 并发度实验（release，参考机器）：完整扫描
    /// 2 → 129–150 秒，4 → 85–89 秒，8 → 78–82 秒；8 比 4 只快约 6%，系统态 CPU
    /// 却多约 18%，并给磁盘更大的并发元数据压力，所以取 4。仅 dev-caches 时三档
    /// 差异落在测量噪声内（63–84 秒）。
    public static let shared = FileTraversalExecutor(maxConcurrentJobs: 4)
    public let maxConcurrentJobs: Int

    private struct PendingJob: Sendable {
        let id: UUID
        let start: @Sendable () -> Void
        let cancelQueued: @Sendable () -> Void
        let cancelRunning: @Sendable () -> Void
    }

    private enum JobState {
        case submitting
        case cancelledBeforeStart
        case queued
        case running
        case finishing
    }

    /// 扫描由用户发起并等待结果，使用 `.userInitiated`。`.utility` 在 Apple Silicon 上
    /// 倾向调度到能效核，且文件系统元数据读取会被节流；M4 实测（release，同机交替运行）
    /// 完整扫描 194 秒 → 151 秒，仅大文件 89 秒 → 71 秒，CPU 时间基本不变。
    private let queue = DispatchQueue(
        label: "MacCleaner.BlockingFileTraversal",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let workerQueueKey = DispatchSpecificKey<UUID>()
    private let workerQueueID = UUID()
    private let traversalEntryDidRead: (@Sendable (TraversalCancellationToken) -> Void)?
    private let rootOpened: (@Sendable (String) -> Void)?
    private let lock = NSLock()
    private var activeJobs = 0
    private var pendingJobs: [PendingJob] = []
    private var jobStates: [UUID: JobState] = [:]
    private var runningCancellationHandlers: [UUID: @Sendable () -> Void] = [:]

    let tracker = FTSConcurrencyTracker()

    var pendingJobCount: Int {
        lock.withLock { pendingJobs.count }
    }

    var activeJobCount: Int {
        lock.withLock { activeJobs }
    }

    var isExecutingOnWorkerQueue: Bool {
        DispatchQueue.getSpecific(key: workerQueueKey) == workerQueueID
    }

    public init(maxConcurrentJobs: Int) {
        self.traversalEntryDidRead = nil
        self.rootOpened = nil
        precondition(maxConcurrentJobs > 0)
        self.maxConcurrentJobs = maxConcurrentJobs
        queue.setSpecific(key: workerQueueKey, value: workerQueueID)
    }

    package init(
        maxConcurrentJobs: Int,
        traversalEntryDidRead: (@Sendable (TraversalCancellationToken) -> Void)? = nil,
        rootOpened: (@Sendable (String) -> Void)? = nil
    ) {
        self.traversalEntryDidRead = traversalEntryDidRead
        self.rootOpened = rootOpened
        precondition(maxConcurrentJobs > 0)
        self.maxConcurrentJobs = maxConcurrentJobs
        queue.setSpecific(key: workerQueueKey, value: workerQueueID)
    }

    /// 一次 fts 打开扫描根。测试用来确认同一次扫描没有把同一个根打开两遍。
    package func noteRootOpened(_ path: String) {
        rootOpened?(path)
    }

    /// 测试/基准 seam：只能由同 package 的真实 FTS 循环在
    /// `fts_read` 成功后调用，不暴露给外部客户端。
    package func didReadTraversalEntry(_ token: TraversalCancellationToken) {
        traversalEntryDidRead?(token)
    }

    public var diagnostics: FileTraversalDiagnostics {
        let queueState = lock.withLock { (active: activeJobs, pending: pendingJobs.count) }
        let traversalState = tracker.snapshot()
        return FileTraversalDiagnostics(
            activeJobs: queueState.active,
            pendingJobs: queueState.pending,
            peakConcurrentJobs: traversalState.peak,
            totalStartedJobs: traversalState.totalEntries
        )
    }

    public func run<T: Sendable>(
        _ operation: @escaping @Sendable (TraversalCancellationToken) throws -> T
    ) async throws -> T {
        try Task.checkCancellation()

        let id = UUID()
        let token = TraversalCancellationToken()
        reserve(id: id)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let job = PendingJob(
                    id: id,
                    start: { [self] in
                        tracker.enter()
                        let result = Result { try operation(token) }
                        tracker.exit()
                        finish(id: id) {
                            continuation.resume(with: result)
                        }
                    },
                    cancelQueued: {
                        continuation.resume(throwing: CancellationError())
                    },
                    cancelRunning: {
                        token.cancel()
                    }
                )
                submit(job)
            }
        } onCancel: {
            self.cancel(id: id)
        }
    }

    func runBlocking<T: Sendable>(
        _ operation: @escaping @Sendable (TraversalCancellationToken) throws -> T
    ) throws -> T {
        let id = UUID()
        let token = TraversalCancellationToken()
        let semaphore = DispatchSemaphore(value: 0)
        let resultBox = SynchronousTraversalResult<T>()
        reserve(id: id)

        let job = PendingJob(
            id: id,
            start: { [self] in
                tracker.enter()
                let result = Result { try operation(token) }
                tracker.exit()
                finish(id: id) {
                    resultBox.store(result)
                    semaphore.signal()
                }
            },
            cancelQueued: {},
            cancelRunning: {
                token.cancel()
            }
        )
        submit(job)
        semaphore.wait()
        return try resultBox.take().get()
    }

    private func reserve(id: UUID) {
        lock.withLock {
            jobStates[id] = .submitting
        }
    }

    private func submit(_ job: PendingJob) {
        var jobToStart: PendingJob?
        var cancelQueued: (@Sendable () -> Void)?

        lock.lock()
        switch jobStates[job.id] {
        case .submitting:
            if activeJobs < maxConcurrentJobs && pendingJobs.isEmpty {
                activeJobs += 1
                jobStates[job.id] = .running
                runningCancellationHandlers[job.id] = job.cancelRunning
                jobToStart = job
            } else {
                pendingJobs.append(job)
                jobStates[job.id] = .queued
            }
        case .cancelledBeforeStart:
            jobStates[job.id] = .finishing
            cancelQueued = job.cancelQueued
        default:
            assertionFailure("Unexpected traversal job state during submission")
        }
        lock.unlock()

        if let cancelQueued {
            cancelQueued()
            removeFinishedState(id: job.id)
        }
        if let jobToStart {
            queue.async(execute: jobToStart.start)
        }
    }

    private func cancel(id: UUID) {
        var cancellation: (@Sendable () -> Void)?
        var removeStateAfterCancellation = false

        lock.lock()
        switch jobStates[id] {
        case .submitting:
            jobStates[id] = .cancelledBeforeStart
        case .queued:
            if let index = pendingJobs.firstIndex(where: { $0.id == id }) {
                let job = pendingJobs.remove(at: index)
                jobStates[id] = .finishing
                cancellation = job.cancelQueued
                removeStateAfterCancellation = true
            }
        case .running:
            cancellation = runningCancellationHandlers[id]
        case .cancelledBeforeStart, .finishing, nil:
            break
        }
        lock.unlock()

        cancellation?()
        if removeStateAfterCancellation {
            removeFinishedState(id: id)
        }
    }

    private func finish(id: UUID, resume: @Sendable () -> Void) {
        var nextJob: PendingJob?

        lock.lock()
        guard case .running = jobStates[id] else {
            lock.unlock()
            assertionFailure("Traversal job completed from a non-running state")
            return
        }
        jobStates[id] = .finishing
        runningCancellationHandlers.removeValue(forKey: id)
        activeJobs -= 1
        if let pendingJob = pendingJobs.first {
            pendingJobs.removeFirst()
            nextJob = pendingJob
            activeJobs += 1
            jobStates[pendingJob.id] = .running
            runningCancellationHandlers[pendingJob.id] = pendingJob.cancelRunning
        }
        lock.unlock()

        resume()
        removeFinishedState(id: id)
        if let nextJob {
            queue.async(execute: nextJob.start)
        }
    }

    private func removeFinishedState(id: UUID) {
        lock.withLock {
            if case .finishing = jobStates[id] {
                jobStates.removeValue(forKey: id)
            }
        }
    }
}

private final class SynchronousTraversalResult<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, any Error>?

    func store(_ result: Result<Value, any Error>) {
        lock.withLock {
            self.result = result
        }
    }

    func take() -> Result<Value, any Error> {
        lock.withLock {
            guard let result else {
                preconditionFailure("Traversal completed without a result")
            }
            return result
        }
    }
}
