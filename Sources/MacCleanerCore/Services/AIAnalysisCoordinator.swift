import Foundation
import os

/// 退避时钟边界：便于测试替换为立即返回的实现。
public protocol AIRetryClock: Sendable {
    func sleep(forAttempt attempt: Int, retryAfter: TimeInterval?) async throws
}

/// 分析调用方。取消只结束同一标识上的在飞分析。
public enum AIAnalysisCaller {
    public static let unspecified = "unspecified"
    public static let results = "results"
    public static let activityMonitor = "activity-monitor"
}

/// 生产退避时钟：429/5xx 按 0.5 秒、1 秒两次退避，尊重 Retry-After。
/// 时长钳制在 0 到 30 秒；调用方任务被取消时睡眠立即结束。
public struct BackoffRetryClock: AIRetryClock {
    public static let maximumDelay: TimeInterval = 30

    public init() {}

    public static func clampedDelay(forAttempt attempt: Int, retryAfter: TimeInterval?) -> TimeInterval {
        let raw = retryAfter ?? (attempt == 0 ? 0.5 : 1.0)
        guard raw.isFinite else { return 0 }
        return min(max(raw, 0), maximumDelay)
    }

    public func sleep(forAttempt attempt: Int, retryAfter: TimeInterval?) async throws {
        let delay = Self.clampedDelay(forAttempt: attempt, retryAfter: retryAfter)
        guard delay > 0 else { return }
        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
    }
}

/// 编排显式 AI 分析：缓存命中不联网，只有用户显式 analyze
/// 才调用 provider。每批最多 10 项、最多 2 个并发请求，支持取消；
/// 重查失败保留旧缓存。AI 结果不改变任何选择状态。
public actor AIAnalysisCoordinator {
    public static let maxBatchSize = 10
    public static let maxConcurrentBatches = 2
    public static let maxRetries = 2
    private static let logger = Logger(subsystem: "com.maccleaner.core", category: "AIAnalysis")

    private let provider: any AIAssessmentProviding
    private let cache: AIAssessmentCache
    private let keyManager: any APIKeyManaging
    private let retryClock: any AIRetryClock
    private var generations: [String: UInt64] = [:]
    private var inflight: [String: [UUID: Task<[String: AIAssessmentState], Never>]] = [:]

    public init(
        provider: any AIAssessmentProviding,
        cache: AIAssessmentCache,
        retryClock: any AIRetryClock = BackoffRetryClock(),
        keyManager: any APIKeyManaging = UserDefaultsAPIKeyStore()
    ) {
        self.provider = provider
        self.cache = cache
        self.retryClock = retryClock
        self.keyManager = keyManager
    }

    /// 只读本地缓存和 API Key 配置状态，不调用 provider。
    /// 缓存命中时无论是否配置 key 都直接展示——删除 key 不影响已有缓存；
    /// 缓存缺失时才区分 notConfigured / notAnalyzed。
    public func state(for subject: AIAssessmentSubject) async throws -> AIAssessmentState {
        if let cached = try await cache.lookup(fingerprint: subject.fingerprint) {
            return .cached(cached)
        }
        guard (try? keyManager.isConfigured()) ?? false else { return .notConfigured }
        return .notAnalyzed
    }

    /// 批量只读状态查询，同样不触发网络请求。
    public func states(for subjects: [AIAssessmentSubject]) async -> [String: AIAssessmentState] {
        var result: [String: AIAssessmentState] = [:]
        for subject in subjects {
            if let state = try? await state(for: subject) {
                result[subject.subjectID] = state
            }
        }
        return result
    }

    /// 用户显式发起的分析。`forceRefresh: false` 时缓存命中项不请求；
    /// `true` 时重查全部，失败保留旧缓存。`caller` 相同的分析共用取消代号。
    public func analyze(
        _ subjects: [AIAssessmentSubject],
        forceRefresh: Bool,
        caller: String = AIAnalysisCaller.unspecified
    ) async -> [String: AIAssessmentState] {
        let generationAtStart = generations[caller] ?? 0
        let id = UUID()
        let task = Task { [subjects, forceRefresh, caller, generationAtStart] in
            await self.execute(
                subjects,
                forceRefresh: forceRefresh,
                caller: caller,
                generation: generationAtStart
            )
        }
        var tasks = inflight[caller] ?? [:]
        tasks[id] = task
        inflight[caller] = tasks
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        inflight[caller]?.removeValue(forKey: id)
        return result
    }

    /// 取消当前分析：不再启动新批次，在飞请求完成后不再覆盖状态。
    /// 只取消 `caller` 相同的分析，其它调用方继续。
    public func cancelCurrentAnalysis(caller: String = AIAnalysisCaller.unspecified) {
        generations[caller, default: 0] &+= 1
        let tasks = inflight[caller] ?? [:]
        for task in tasks.values {
            task.cancel()
        }
    }

    private func execute(
        _ subjects: [AIAssessmentSubject],
        forceRefresh: Bool,
        caller: String,
        generation generationAtStart: UInt64
    ) async -> [String: AIAssessmentState] {
        guard (try? keyManager.isConfigured()) ?? false else {
            // 未配置 key：不发起任何请求。缓存命中项保留展示
            // （删除 key 不影响已有缓存），只有缓存缺失项才报 notConfigured。
            var states: [String: AIAssessmentState] = [:]
            for subject in subjects {
                if let cached = try? await cache.lookup(fingerprint: subject.fingerprint) {
                    states[subject.subjectID] = .cached(cached)
                } else {
                    states[subject.subjectID] = .notConfigured
                }
            }
            return states
        }

        var result: [String: AIAssessmentState] = [:]
        var pending: [AIAssessmentSubject] = []

        for subject in subjects {
            if !forceRefresh,
               let cached = try? await cache.lookup(fingerprint: subject.fingerprint) {
                result[subject.subjectID] = .cached(cached)
            } else {
                pending.append(subject)
            }
        }

        var batches: [[AIAssessmentSubject]] = []
        var offset = 0
        while offset < pending.count {
            batches.append(Array(pending[offset..<min(offset + Self.maxBatchSize, pending.count)]))
            offset += Self.maxBatchSize
        }

        var index = 0
        while index < batches.count {
            if isCancelled(caller: caller, generation: generationAtStart) { break }
            let slice = Array(batches[index..<min(index + Self.maxConcurrentBatches, batches.count)])
            let outcomes = await withTaskGroup(of: [String: AIAssessmentState].self) { group in
                for batch in slice {
                    group.addTask {
                        await self.performBatch(
                            batch,
                            caller: caller,
                            generation: generationAtStart
                        )
                    }
                }
                var collected: [String: AIAssessmentState] = [:]
                for await states in group {
                    collected.merge(states) { _, new in new }
                }
                return collected
            }
            result.merge(outcomes) { _, new in new }
            index += slice.count
        }

        // 取消后未启动的批次不请求，标记为已取消并保留旧缓存。
        if index < batches.count {
            for batch in batches[index...] {
                for subject in batch {
                    result[subject.subjectID] = await cancelledState(for: subject)
                }
            }
        }
        return result
    }

    // MARK: - 私有

    private func isCancelled(caller: String, generation: UInt64) -> Bool {
        Task.isCancelled || (generations[caller] ?? 0) != generation
    }

    private func performBatch(
        _ batch: [AIAssessmentSubject],
        caller: String,
        generation generationAtStart: UInt64
    ) async -> [String: AIAssessmentState] {
        var attempt = 0
        while true {
            if isCancelled(caller: caller, generation: generationAtStart) {
                return await cancelledStates(batch)
            }
            do {
                let result = try await provider.assess(batch)
                if isCancelled(caller: caller, generation: generationAtStart) {
                    return await cancelledStates(batch)
                }
                return await states(for: batch, from: result)
            } catch let error as DeepSeekClientError {
                switch error {
                case let .rateLimited(retryAfter):
                    switch await retryBackoff(
                        attempt: attempt,
                        retryAfter: retryAfter,
                        caller: caller,
                        generation: generationAtStart
                    ) {
                    case .retry:
                        attempt += 1
                        continue
                    case .cancelled:
                        return await cancelledStates(batch)
                    case .stop:
                        return await failedStates(batch, message: "请求过于频繁，请稍后重试")
                    }
                case .serviceUnavailable:
                    switch await retryBackoff(
                        attempt: attempt,
                        retryAfter: nil,
                        caller: caller,
                        generation: generationAtStart
                    ) {
                    case .retry:
                        attempt += 1
                        continue
                    case .cancelled:
                        return await cancelledStates(batch)
                    case .stop:
                        return await failedStates(batch, message: "AI 服务暂时不可用")
                    }
                case .authentication:
                    return await failedStates(batch, message: "API Key 无效，请检查设置")
                case .httpStatus(let status):
                    return await failedStates(batch, message: "请求失败（HTTP \(status)）")
                case .transport:
                    return await failedStates(batch, message: "网络连接失败")
                case .invalidResponse:
                    return await failedStates(batch, message: "AI 服务返回了无法识别的响应，请重试")
                }
            } catch let failure as AIResponseFailure {
                return await failedStates(batch, message: failure.userMessage)
            } catch {
                if error is CancellationError {
                    return await cancelledStates(batch)
                }
                return await unexpectedFailureStates(batch, error: error)
            }
        }
    }

    /// 未归类的错误：只记录错误类型与批大小，不记录内容。
    private func unexpectedFailureStates(
        _ batch: [AIAssessmentSubject],
        error: any Error
    ) async -> [String: AIAssessmentState] {
        Self.logger.error(
            "AI analysis failed: error=\(String(describing: type(of: error)), privacy: .public) batch=\(batch.count, privacy: .public)"
        )
        return await failedStates(batch, message: "AI 分析失败，请重试")
    }

    /// 逐条落地：通过校验的写缓存；字段不合格的按原因失败；缺项标记缺失。
    /// 失败一律不覆盖旧缓存。
    private func states(
        for batch: [AIAssessmentSubject],
        from result: AIAssessmentBatch
    ) async -> [String: AIAssessmentState] {
        let expectedIDs = Set(batch.map(\.subjectID))
        var states: [String: AIAssessmentState] = [:]
        for assessment in result.assessments where expectedIDs.contains(assessment.subjectID) {
            try? await cache.put(assessment)
            states[assessment.subjectID] = .fresh(assessment)
        }
        for subject in batch where states[subject.subjectID] == nil {
            let message = result.failures[subject.subjectID]?.userMessage ?? "AI 响应缺少该对象"
            states[subject.subjectID] = await failedState(for: subject, message: message)
        }
        return states
    }

    private enum RetryStep {
        case retry
        case stop
        case cancelled
    }

    /// 退避并检查取消。睡眠在调用方任务被取消时立即结束。
    private func retryBackoff(
        attempt: Int,
        retryAfter: TimeInterval?,
        caller: String,
        generation generationAtStart: UInt64
    ) async -> RetryStep {
        guard attempt < Self.maxRetries else { return .stop }
        do {
            try await retryClock.sleep(forAttempt: attempt, retryAfter: retryAfter)
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .stop
        }
        if isCancelled(caller: caller, generation: generationAtStart) {
            return .cancelled
        }
        return .retry
    }

    private func failedStates(_ batch: [AIAssessmentSubject], message: String) async -> [String: AIAssessmentState] {
        var states: [String: AIAssessmentState] = [:]
        for subject in batch {
            states[subject.subjectID] = await failedState(for: subject, message: message)
        }
        return states
    }

    private func failedState(for subject: AIAssessmentSubject, message: String) async -> AIAssessmentState {
        let previous = try? await cache.lookup(fingerprint: subject.fingerprint)
        return .failed(message: message, previous: previous ?? nil)
    }

    private func cancelledStates(_ batch: [AIAssessmentSubject]) async -> [String: AIAssessmentState] {
        var states: [String: AIAssessmentState] = [:]
        for subject in batch {
            states[subject.subjectID] = await cancelledState(for: subject)
        }
        return states
    }

    private func cancelledState(for subject: AIAssessmentSubject) async -> AIAssessmentState {
        let previous = try? await cache.lookup(fingerprint: subject.fingerprint)
        return .failed(message: "分析已取消", previous: previous ?? nil)
    }
}
