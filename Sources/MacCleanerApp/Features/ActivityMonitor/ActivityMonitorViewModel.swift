import Foundation
import MacCleanerCore
import os.log

private let logger = Logger(subsystem: "com.maccleaner.app", category: "ActivityMonitor")

/// 进程列表获取边界：测试用预制列表替代真实 ps。
protocol ProcessListFetching: Sendable {
    func fetchAll() async throws -> [RunningProcess]
}

/// 进程主体构造边界。指纹计算（JSON 与 SHA-256）经此注入，测试可计数。
protocol ProcessSubjectMaking: Sendable {
    func processSubject(for process: RunningProcess) throws -> AIAssessmentSubject
}

extension AIAssessmentSubjectFactory: ProcessSubjectMaking {}

/// 进程终止的本地拒绝原因。AI 结论无权影响终止裁决。
enum ProcessTerminationError: Error, Equatable, Sendable {
    /// 本地 guard 判定进程受保护（自身、helper、非法 PID）。
    case protectedProcess
    /// 无法解析进程身份，不可终止。
    case identityUnavailable
    /// 扫描后的身份与当前进程不一致。
    case identityChanged
    /// `kill` 返回 EPERM。
    case permissionDenied
    /// `kill` 返回 ESRCH，进程已经退出。
    case processExited
    /// 信号已送出，等待后进程仍在。
    case stillRunning
    /// 其他信号发送失败。
    case failed
}

enum ProcessTerminationOutcome {
    static func error(for attempt: ProcessTerminationAttempt) -> ProcessTerminationError? {
        switch attempt {
        case .sent: return nil
        case .protectedProcess: return .protectedProcess
        case .identityUnavailable: return .identityUnavailable
        case .identityChanged: return .identityChanged
        case .permissionDenied: return .permissionDenied
        case .noSuchProcess: return .processExited
        case .failed: return .failed
        }
    }

    static func describe(_ error: ProcessTerminationError) -> String {
        switch error {
        case .protectedProcess: return "受保护进程"
        case .identityUnavailable: return "无法验证进程身份"
        case .identityChanged: return "进程身份已变化"
        case .permissionDenied: return "无权限"
        case .processExited: return "进程已退出"
        case .stillRunning: return "进程仍在运行，可以强制结束"
        case .failed: return "终止失败"
        }
    }
}

protocol ProcessExitWaiting: Sendable {
    func waitUntilExited(pid: Int32, timeout: Duration) async -> Bool
}

struct PollingProcessExitWaiter: ProcessExitWaiting {
    var pollInterval: Duration = .milliseconds(200)
    var isRunning: @Sendable (Int32) -> Bool = { kill($0, 0) == 0 }

    func waitUntilExited(pid: Int32, timeout: Duration) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if !isRunning(pid) { return true }
            let remaining = deadline - clock.now
            if remaining <= .zero { break }
            try? await Task.sleep(for: min(pollInterval, remaining))
        }
        return !isRunning(pid)
    }
}

/// 进程终止边界：拒绝时不得发送任何信号。
protocol ProcessTerminating: Sendable {
    func terminate(_ process: RunningProcess, force: Bool) async -> ProcessTerminationError?
}

extension ProcessFetcher: ProcessListFetching, ProcessTerminating {
    func terminate(_ process: RunningProcess, force: Bool) async -> ProcessTerminationError? {
        ProcessTerminationOutcome.error(for: await attemptTermination(process, force: force))
    }
}

@Observable
@MainActor
final class ActivityMonitorViewModel {
    enum Phase: Equatable {
        case idle
        case loading
        case monitoring
        case failed(String)
    }

    typealias SortKey = ProcessSortKey

    // MARK: - Published state

    var phase: Phase = .idle
    var processes: [RunningProcess] = []
    var searchText: String = "" {
        didSet { scheduleSearchUpdate() }
    }
    /// AI 分析状态筛选（只读已有状态，不触发分析）。
    var selectedAssessmentStatuses: Set<AssessmentStatus> = [] {
        didSet { scheduleSearchUpdate() }
    }
    var sortKey: SortKey = .memory {
        didSet { scheduleSearchUpdate() }
    }
    var sortAscending: Bool = false {
        didSet { scheduleSearchUpdate() }
    }
    /// 搜索 + 筛选 + 排序后的可见进程。
    private(set) var filteredProcesses: [RunningProcess] = []
    /// 可见进程按应用聚合后的分组（只含匹配的进程）。
    private(set) var filteredGroups: [ProcessGroup] = []
    /// 已展开的分组 id；分组键稳定，自动刷新不会丢失。
    private(set) var expandedGroupIDs: Set<String> = []
    private var searchTask: Task<Void, Never>?
    var selectedProcess: RunningProcess? = nil {
        didSet {
            guard oldValue?.id != selectedProcess?.id else { return }
            lastError = nil
            terminationError = nil
            offerForceQuit = false
        }
    }
    /// SIGTERM 之后进程仍在，界面可以改走强制终止。
    var offerForceQuit = false
    var showKillConfirm: Bool = false
    var pendingKillProcess: RunningProcess? = nil
    var pendingForceKill: Bool = false
    var lastError: String? = nil
    var terminationError: ProcessTerminationError? = nil

    // MARK: - AI 状态（按 fingerprint 索引，独立于进程列表刷新）

    /// 按进程 fingerprint 索引的 AI 判断状态。开始监控时清空并重读。
    /// 未配置和未分析每轮重读本地缓存，绝不自动联网。
    private(set) var assessmentStates: [String: AIAssessmentState] = [:]
    /// pid → fingerprint 映射，供 UI 按进程查状态。
    private var fingerprints: [Int32: String] = [:]
    private var subjects: [Int32: AIAssessmentSubject] = [:]
    /// 每次分析与取消各递增。返回时编号已变则丢弃，避免旧请求覆盖界面。
    private var analysisRequestID: UInt64 = 0

    // MARK: - Private

    private let fetcher: any ProcessListFetching
    private let terminationService: any ProcessTerminating
    private let exitWaiter: any ProcessExitWaiting
    private let aiService: any AIAnalysisServing
    private let subjectFactory: any ProcessSubjectMaking
    private var refreshTask: Task<Void, Never>?
    /// 指纹按（进程号，启动时间）缓存。CPU、内存等证据每次用当前进程重建。
    private var fingerprintCache: [ActivityMonitorSubjectPreparer.Key: String] = [:]
    /// 自动刷新间隔。测试可缩短，生产保持 3 秒。
    var refreshInterval: Duration = .seconds(3)
    private(set) var isWindowVisible = true
    /// 实际重建搜索索引的次数。没有搜索词和状态筛选时保持 0。
    private(set) var searchIndexBuildCount = 0
    private(set) var lastSearchBuildWasOnMainThread = false

    init(
        fetcher: any ProcessListFetching = ProcessFetcher(),
        terminationService: (any ProcessTerminating)? = nil,
        exitWaiter: any ProcessExitWaiting = PollingProcessExitWaiter(),
        aiService: any AIAnalysisServing,
        subjectFactory: any ProcessSubjectMaking = AIAssessmentSubjectFactory()
    ) {
        self.fetcher = fetcher
        self.terminationService = terminationService ?? ProcessFetcher()
        self.exitWaiter = exitWaiter
        self.aiService = aiService
        self.subjectFactory = subjectFactory
    }

    // MARK: - Computed

    /// 搜索引擎接入：文本匹配覆盖名称、路径、用户、PID 和已有 AI 文本；
    /// AI 分析状态筛选只读取已有状态。纯本地，不调用 DeepSeek。
    /// 没有搜索词和状态筛选时不重建索引，只排序当前列表。
    private func updateFilteredProcesses() async {
        let key = sortKey
        let ascending = sortAscending
        guard isFiltered else {
            filteredProcesses = ProcessGrouping.sorted(processes, by: key, ascending: ascending)
            filteredGroups = ProcessGrouping.groups(from: processes, sortKey: key, ascending: ascending)
            return
        }
        let snapshots = searchSnapshots()
        let query = ResultSearchQuery(
            text: searchText,
            risks: [],
            recommendations: [],
            assessmentStatuses: selectedAssessmentStatuses,
            sortMode: .relevance
        )
        let byPID = Dictionary(processes.map { ($0.id, $0) }) { first, _ in first }
        let outcome = await Task.detached {
            ActivityMonitorSearchBuilder.match(snapshots: snapshots, query: query)
        }.value
        searchIndexBuildCount += 1
        lastSearchBuildWasOnMainThread = outcome.builtOnMainThread
        let matched = outcome.ids.compactMap { Int32($0) }.compactMap { byPID[$0] }
        filteredProcesses = ProcessGrouping.sorted(matched, by: key, ascending: ascending)
        filteredGroups = ProcessGrouping.groups(from: matched, sortKey: key, ascending: ascending)
    }

    private func searchSnapshots() -> [ActivityMonitorSearchBuilder.Snapshot] {
        processes.map { process in
            let state = assessmentState(for: process)
            let assessment = state?.assessment
            return ActivityMonitorSearchBuilder.Snapshot(
                id: process.id,
                name: process.name,
                path: process.path,
                user: process.user,
                bundleIdentifier: process.identity?.bundleIdentifier,
                residentMemoryBytes: process.residentMemoryBytes,
                aiText: assessment.map {
                    ([$0.summary, $0.explanation] + $0.evidence).joined(separator: " ")
                },
                risk: assessment?.risk,
                recommendation: assessment?.recommendation,
                confidence: assessment?.confidence,
                assessmentStatus: AssessmentStatus(state)
            )
        }
    }

    func isExpanded(groupID: String) -> Bool {
        expandedGroupIDs.contains(groupID)
    }

    func setExpanded(_ expanded: Bool, groupID: String) {
        expandedGroupIDs = expanded
            ? expandedGroupIDs.union([groupID])
            : expandedGroupIDs.subtracting([groupID])
    }

    /// 测试入口：跳过 150ms debounce 立即重算可见进程。
    func updateSearchResultsImmediatelyForTesting() async {
        searchTask?.cancel()
        await updateFilteredProcesses()
    }

    /// 输入 150ms debounce；新输入取消上次 search task。
    private func scheduleSearchUpdate() {
        searchTask?.cancel()
        searchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            await self?.updateFilteredProcesses()
        }
    }

    func setWindowVisible(_ visible: Bool) {
        isWindowVisible = visible
    }

    var totalMemoryUsage: UInt64 {
        filteredProcesses.reduce(0) { $0 + $1.residentMemoryBytes }
    }

    var processCount: Int {
        filteredProcesses.count
    }

    var isFiltered: Bool {
        !searchText.isEmpty
            || !selectedAssessmentStatuses.isEmpty
    }

    var totalProcessCount: Int {
        processes.count
    }

    /// 按进程查询 AI 状态。
    func assessmentState(for process: RunningProcess) -> AIAssessmentState? {
        guard let fingerprint = fingerprints[process.id] else { return nil }
        return assessmentStates[fingerprint]
    }

    // MARK: - Actions

    func startMonitoring() {
        refreshTask?.cancel()
        clearAIMemory()
        phase = .loading

        refreshTask = Task {
            do {
                let result = try await fetcher.fetchAll()
                processes = result
                await updateAIStates()
                phase = .monitoring
                logger.notice("loaded \(result.count) processes")
            } catch {
                phase = .failed(error.localizedDescription)
                logger.error("fetch failed: \(error.localizedDescription)")
                return
            }

            // 每 3 秒自动刷新。窗口不可见时跳过本轮。未配置和未分析的指纹每轮重读本地缓存，不联网。
            while !Task.isCancelled {
                try? await Task.sleep(for: refreshInterval)
                guard !Task.isCancelled else { break }
                guard isWindowVisible else { continue }
                do {
                    let result = try await fetcher.fetchAll()
                    // 保持选中状态
                    let selectedPID = selectedProcess?.id
                    processes = result
                    await updateAIStates()
                    if let pid = selectedPID {
                        selectedProcess = result.first { $0.id == pid }
                    }
                } catch {
                    logger.warning("refresh failed: \(error.localizedDescription)")
                }
            }
        }
    }

    func stopMonitoring() {
        refreshTask?.cancel()
        refreshTask = nil
    }

    func refresh() async {
        do {
            let result = try await fetcher.fetchAll()
            processes = result
            await updateAIStates()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// 未配置、未分析或还没读过的 fingerprint 重读本地缓存。
    /// 已有结论不重复读取。已退出进程的内存状态被移除。
    /// 指纹命中（进程号，启动时间）缓存时不再计算；主体在主线程外组装。
    private func updateAIStates() async {
        let current = processes
        let cache = fingerprintCache
        let factory = subjectFactory
        let settled = settledFingerprints
        let prepared = await Task.detached {
            ActivityMonitorSubjectPreparer.prepare(
                processes: current,
                cache: cache,
                factory: factory,
                settledFingerprints: settled
            )
        }.value

        for subject in prepared.pending {
            if let state = try? await aiService.state(for: subject) {
                assessmentStates[subject.fingerprint] = state
            }
        }

        let liveFingerprints = Set(prepared.fingerprints.values)
        assessmentStates = assessmentStates.filter { liveFingerprints.contains($0.key) }
        fingerprints = prepared.fingerprints
        subjects = prepared.subjects
        fingerprintCache = prepared.cache
        await updateFilteredProcesses()
    }

    private var settledFingerprints: Set<String> {
        Set(assessmentStates.compactMap { fingerprint, state in
            shouldReread(state) ? nil : fingerprint
        })
    }

    private func clearAIMemory() {
        assessmentStates = [:]
        fingerprints = [:]
        subjects = [:]
        fingerprintCache = [:]
    }

    private func shouldReread(_ state: AIAssessmentState?) -> Bool {
        switch state {
        case nil, .notConfigured, .notAnalyzed:
            return true
        default:
            return false
        }
    }

    /// 用户点击单项“AI 分析此进程”。
    func analyze(_ process: RunningProcess) async {
        await runAnalysis(for: process, forceRefresh: false)
    }

    /// 用户点击“AI 重新检查”：强制联网，失败保留旧结果。
    func reanalyze(_ process: RunningProcess) async {
        await runAnalysis(for: process, forceRefresh: true)
    }

    private func runAnalysis(for process: RunningProcess, forceRefresh: Bool) async {
        guard let subject = subjects[process.id] else { return }
        analysisRequestID &+= 1
        let requestID = analysisRequestID
        assessmentStates[subject.fingerprint] = .loading(
            previous: assessmentStates[subject.fingerprint]?.assessment
        )
        await updateFilteredProcesses()
        let states = await aiService.analyze(
            [subject],
            forceRefresh: forceRefresh,
            caller: AIAnalysisCaller.activityMonitor
        )
        guard requestID == analysisRequestID else { return }
        if let state = states[subject.subjectID] {
            assessmentStates[subject.fingerprint] = state
        }
        await updateFilteredProcesses()
    }

    /// 用户在详情面板取消单进程分析：恢复加载中的状态并取消请求。
    func cancelAIAnalysis() async {
        analysisRequestID &+= 1
        for (fingerprint, state) in assessmentStates {
            if case let .loading(previous) = state {
                assessmentStates[fingerprint] = previous.map { .cached($0) } ?? .notAnalyzed
            }
        }
        await updateFilteredProcesses()
        await aiService.cancelCurrentAnalysis(caller: AIAnalysisCaller.activityMonitor)
    }

    // MARK: - 终止（始终经过本地 guard，AI 结果只作解释信息）

    /// 请求终止进程（快照进程信息，弹出确认对话框）
    func requestKill(pid: Int32, force: Bool = false) {
        pendingKillProcess = processes.first { $0.id == pid }
        pendingForceKill = force
        showKillConfirm = true
    }

    /// 确认终止进程（终止前由 guard 重新验证进程身份）
    func confirmKill() {
        guard let proc = pendingKillProcess else { return }
        let force = pendingForceKill

        pendingKillProcess = nil
        pendingForceKill = false
        showKillConfirm = false

        Task {
            await requestTermination(proc, force: force)
        }
    }

    /// 执行终止：本地 guard 是唯一裁决；AI 建议不参与。
    /// 拒绝时不发送任何信号，只记录错误。
    func requestTermination(_ process: RunningProcess, force: Bool = false) async {
        let error = await terminationService.terminate(process, force: force)
        if let error {
            terminationError = error
            offerForceQuit = false
            lastError = "无法终止进程 \(process.id)：\(ProcessTerminationOutcome.describe(error))"
            logger.error("failed to kill pid \(process.id)")
            return
        }
        if !force {
            let exited = await exitWaiter.waitUntilExited(pid: process.id, timeout: .seconds(3))
            if !exited {
                terminationError = .stillRunning
                offerForceQuit = true
                lastError = "无法终止进程 \(process.id)：\(ProcessTerminationOutcome.describe(.stillRunning))"
                logger.notice("pid \(process.id) still running after SIGTERM")
                return
            }
        }
        terminationError = nil
        offerForceQuit = false
        lastError = nil
        logger.notice("terminated pid \(process.id) (force=\(force))")
        processes = processes.filter { $0.id != process.id }
        await updateFilteredProcesses()
        if selectedProcess?.id == process.id {
            selectedProcess = nil
        }
    }

    func cancelKill() {
        pendingKillProcess = nil
        pendingForceKill = false
        showKillConfirm = false
    }

}

/// 在主线程外按（进程号，启动时间）复用指纹，并用当前进程事实重建证据。
enum ActivityMonitorSubjectPreparer {
    struct Key: Hashable, Sendable {
        var pid: Int32
        var startTimeTicks: UInt64
    }

    struct Result: Sendable {
        var fingerprints: [Int32: String]
        var subjects: [Int32: AIAssessmentSubject]
        var pending: [AIAssessmentSubject]
        var cache: [Key: String]
    }

    static func prepare(
        processes: [RunningProcess],
        cache: [Key: String],
        factory: any ProcessSubjectMaking,
        settledFingerprints: Set<String>
    ) -> Result {
        var fingerprints: [Int32: String] = [:]
        var subjects: [Int32: AIAssessmentSubject] = [:]
        var pending: [AIAssessmentSubject] = []
        var nextCache: [Key: String] = [:]
        for process in processes {
            guard let subject = subject(for: process, cache: cache, factory: factory, into: &nextCache) else {
                continue
            }
            fingerprints[process.id] = subject.fingerprint
            subjects[process.id] = subject
            if !settledFingerprints.contains(subject.fingerprint) {
                pending.append(subject)
            }
        }
        return Result(
            fingerprints: fingerprints,
            subjects: subjects,
            pending: pending,
            cache: nextCache
        )
    }

    private static func subject(
        for process: RunningProcess,
        cache: [Key: String],
        factory: any ProcessSubjectMaking,
        into nextCache: inout [Key: String]
    ) -> AIAssessmentSubject? {
        let key = Key(pid: process.id, startTimeTicks: process.identity?.startTimeTicks ?? 0)
        let fingerprint: String
        if let cached = cache[key] {
            fingerprint = cached
        } else if let made = try? factory.processSubject(for: process) {
            fingerprint = made.fingerprint
        } else {
            return nil
        }
        nextCache[key] = fingerprint
        return .process(
            id: "process:\(process.id)",
            fingerprint: fingerprint,
            evidence: evidence(for: process)
        )
    }

    private static func evidence(for process: RunningProcess) -> ProcessAIEvidence {
        let identity = process.identity
        return ProcessAIEvidence(
            pid: process.id,
            executablePath: identity?.executablePath ?? process.path,
            executableName: process.name,
            bundleIdentifier: identity?.bundleIdentifier,
            owner: process.user,
            cpuPercent: process.cpuPercent,
            residentMemoryBytes: process.residentMemoryBytes,
            elapsedSeconds: process.elapsedSeconds,
            signedByApple: process.signedByApple
        )
    }
}

/// 搜索文档与索引在协作线程池上构建，避免占用主线程。
enum ActivityMonitorSearchBuilder {
    struct Snapshot: Sendable {
        var id: Int32
        var name: String
        var path: String
        var user: String
        var bundleIdentifier: String?
        var residentMemoryBytes: UInt64
        var aiText: String?
        var risk: AIRiskLevel?
        var recommendation: AIRecommendation?
        var confidence: AIConfidence?
        var assessmentStatus: AssessmentStatus
    }

    struct Outcome: Sendable {
        var ids: [String]
        var builtOnMainThread: Bool
    }

    static func match(snapshots: [Snapshot], query: ResultSearchQuery) -> Outcome {
        let documents = snapshots.map { snapshot in
            SearchDocument(
                id: String(snapshot.id),
                basename: snapshot.name,
                path: snapshot.path,
                tags: [snapshot.user, String(snapshot.id)],
                bundleIdentifier: snapshot.bundleIdentifier,
                aiText: snapshot.aiText,
                module: nil,
                allocatedSize: Int64(snapshot.residentMemoryBytes),
                risk: snapshot.risk,
                recommendation: snapshot.recommendation,
                confidence: snapshot.confidence,
                assessmentStatus: snapshot.assessmentStatus
            )
        }
        return Outcome(
            ids: ResultSearchEngine(documents: documents).search(query).map(\.id),
            builtOnMainThread: Thread.isMainThread
        )
    }
}
