import Foundation
import Testing
import MacCleanerCore
@testable import DevClean

extension RunningProcess {
    static func appFixture(
        pid: Int32 = 4_242,
        name: String = "Example",
        path: String = "/Applications/Example.app/Contents/MacOS/Example",
        user: String = "me",
        cpuPercent: Double = 1.5,
        residentMemoryBytes: UInt64 = 50_000_000,
        elapsedSeconds: UInt64? = 3_600,
        identity: ProcessIdentity? = ProcessIdentity(
            pid: 4_242,
            executablePath: "/Applications/Example.app/Contents/MacOS/Example",
            startTimeTicks: 9_999,
            bundleIdentifier: "com.example.app"
        )
    ) -> RunningProcess {
        RunningProcess(
            id: pid,
            name: name,
            path: path,
            user: user,
            cpuPercent: cpuPercent,
            residentMemoryBytes: residentMemoryBytes,
            elapsedSeconds: elapsedSeconds,
            signedByApple: false,
            identity: identity
        )
    }
}

struct ScriptedProcessExitWaiter: ProcessExitWaiting {
    var didExit: Bool

    func waitUntilExited(pid: Int32, timeout: Duration) async -> Bool {
        didExit
    }
}

extension ActivityMonitorViewModel {
    static func fixture(
        aiService: RecordingAIService,
        terminationService: RecordingTerminationService = RecordingTerminationService(),
        exitWaiter: any ProcessExitWaiting = ScriptedProcessExitWaiter(didExit: true),
        processes: [RunningProcess] = [.appFixture()]
    ) async -> ActivityMonitorViewModel {
        let viewModel = ActivityMonitorViewModel(
            fetcher: StubProcessListFetcher(processes: processes),
            terminationService: terminationService,
            exitWaiter: exitWaiter,
            aiService: aiService
        )
        await viewModel.refresh()
        return viewModel
    }
}

@MainActor
@Suite("Activity monitor AI view model")
struct ActivityMonitorAIViewModelTests {
    private func waitUntil(
        _ condition: @MainActor () -> Bool,
        attempts: Int = 100
    ) async {
        for _ in 0..<attempts {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    @Test("进程建议标签直接回答能否结束")
    func recommendationLabelsDescribeTerminationImpact() {
        #expect(AIAssessmentCard.recommendationLabel(.delete, context: .process) == "可以结束")
        #expect(AIAssessmentCard.recommendationLabel(.keep, context: .process) == "结束可能有影响")
        #expect(AIAssessmentCard.recommendationLabel(.inspect, context: .process) == "需确认影响")
        #expect(AIAssessmentCard.recommendationLabel(.unknown, context: .process) == "无法判断")

        #expect(AIAssessmentCard.recommendationLabel(.keep) == "AI 建议保留")
    }

    @Test("未分析状态每轮重读本地缓存，不联网")
    func refreshRechecksUnresolvedStateWithoutAnalyzing() async {
        let ai = RecordingAIService()
        let viewModel = await ActivityMonitorViewModel.fixture(aiService: ai)
        await viewModel.refresh()
        #expect(await ai.analysisCallCount == 0)
        #expect(await ai.stateLookupCount == 2)
    }

    @Test("重新开始监控后未配置会改读为未分析，且不调用 analyze")
    func restartMonitoringRereadsUnresolvedState() async throws {
        let process = RunningProcess.appFixture()
        let subject = try AIAssessmentSubjectFactory().processSubject(for: process)
        let ai = RecordingAIService(states: [subject.subjectID: .notConfigured])
        let viewModel = ActivityMonitorViewModel(
            fetcher: StubProcessListFetcher(processes: [process]),
            aiService: ai
        )

        viewModel.startMonitoring()
        await waitUntil { viewModel.assessmentState(for: process) == .notConfigured }
        await ai.setState(.notAnalyzed, for: subject.subjectID)
        viewModel.startMonitoring()
        await waitUntil { viewModel.assessmentState(for: process) == .notAnalyzed }

        #expect(await ai.analysisCallCount == 0)
        viewModel.stopMonitoring()
    }

    @Test("AI 建议关闭不能绕过本地 guard")
    func recommendationCannotTerminate() async throws {
        let ai = RecordingAIService(result: try AIAssessment.fixture(recommendation: .delete))
        let termination = RecordingTerminationService(result: .protectedProcess)
        let viewModel = await ActivityMonitorViewModel.fixture(
            aiService: ai,
            terminationService: termination
        )
        let process = try #require(viewModel.processes.first)
        await viewModel.analyze(process)
        #expect(await termination.signalCount == 0)
        await viewModel.requestTermination(process)
        #expect(await termination.signalCount == 0)
        #expect(viewModel.terminationError == .protectedProcess)
    }

    @Test("显式分析只请求目标进程，不改变其他状态")
    func analyzeSingleProcess() async throws {
        let ai = RecordingAIService(result: try AIAssessment.fixture())
        let viewModel = await ActivityMonitorViewModel.fixture(aiService: ai)
        await viewModel.refresh()
        #expect(await ai.analysisCallCount == 0)

        let process = try #require(viewModel.processes.first)
        await viewModel.analyze(process)
        #expect(await ai.analysisCallCount == 1)
        #expect(await ai.lastForceRefresh == false)
        let state = viewModel.assessmentState(for: process)
        #expect(state?.assessment != nil)
    }

    @Test("缓存命中展示且不联网")
    func cacheHitDisplaysWithoutNetwork() async throws {
        let cached = try AIAssessment.fixture(summary: "旧结果")
        let process = RunningProcess.appFixture()
        let subject = try AIAssessmentSubjectFactory().processSubject(for: process)
        let ai = RecordingAIService(states: [subject.subjectID: .cached(cached)])
        let viewModel = await ActivityMonitorViewModel.fixture(aiService: ai, processes: [process])
        #expect(await ai.analysisCallCount == 0)
        #expect(viewModel.assessmentState(for: process)?.assessment == cached)
    }

    @Test("重查失败保留旧结果")
    func failedRefreshKeepsPrevious() async throws {
        let cached = try AIAssessment.fixture(summary: "旧结果")
        let process = RunningProcess.appFixture()
        let subject = try AIAssessmentSubjectFactory().processSubject(for: process)
        let ai = RecordingAIService(
            states: [subject.subjectID: .cached(cached)],
            refreshError: TestDoubleError.offline
        )
        let viewModel = await ActivityMonitorViewModel.fixture(aiService: ai, processes: [process])
        await viewModel.reanalyze(process)
        #expect(await ai.lastForceRefresh == true)
        #expect(viewModel.assessmentState(for: process)?.assessment == cached)
    }

    @Test("取消后再次分析，第一次返回不改变界面")
    func staleAnalysisDoesNotOverwriteRestartedState() async throws {
        let process = RunningProcess.appFixture()
        let service = GatedAnalysisService()
        let viewModel = ActivityMonitorViewModel(
            fetcher: StubProcessListFetcher(processes: [process]),
            aiService: service
        )
        await viewModel.refresh()

        let first = Task { await viewModel.analyze(process) }
        await service.waitForPending(1)
        await viewModel.cancelAIAnalysis()
        #expect(viewModel.assessmentState(for: process) == .notAnalyzed)

        let second = Task { await viewModel.analyze(process) }
        await service.waitForPending(2)
        let stale = try AIAssessment.fixture(summary: "第一次的结果")
        await service.releaseNext(state: .fresh(stale))
        await first.value
        #expect(viewModel.assessmentState(for: process) == .loading(previous: nil))

        let current = try AIAssessment.fixture(summary: "第二次的结果")
        await service.releaseNext(state: .fresh(current))
        await second.value
        #expect(viewModel.assessmentState(for: process)?.assessment?.summary == "第二次的结果")
    }

    @Test("终止成功清除错误并移除进程")
    func successfulTerminationRemovesProcess() async throws {
        let termination = RecordingTerminationService()
        let viewModel = await ActivityMonitorViewModel.fixture(
            aiService: RecordingAIService(),
            terminationService: termination
        )
        let process = try #require(viewModel.processes.first)
        await viewModel.requestTermination(process)
        #expect(await termination.signalCount == 1)
        #expect(viewModel.terminationError == nil)
        #expect(viewModel.processes.isEmpty)
        #expect(!viewModel.offerForceQuit)
    }

    @Test("终止失败区分无权限、已退出和受保护进程")
    func terminationFailuresUseDistinctMessages() {
        #expect(ProcessTerminationOutcome.describe(.permissionDenied) == "无权限")
        #expect(ProcessTerminationOutcome.describe(.processExited) == "进程已退出")
        #expect(ProcessTerminationOutcome.describe(.protectedProcess) == "受保护进程")
        #expect(ProcessTerminationOutcome.error(for: .permissionDenied) == .permissionDenied)
        #expect(ProcessTerminationOutcome.error(for: .noSuchProcess) == .processExited)
        #expect(ProcessTerminationOutcome.error(for: .protectedProcess) == .protectedProcess)
        #expect(ProcessTerminationOutcome.error(for: .sent) == nil)
    }

    @Test("SIGTERM 后进程仍在时提示可以强制结束")
    func stillRunningOffersForceQuit() async throws {
        let viewModel = await ActivityMonitorViewModel.fixture(
            aiService: RecordingAIService(),
            exitWaiter: ScriptedProcessExitWaiter(didExit: false)
        )
        let process = try #require(viewModel.processes.first)
        await viewModel.requestTermination(process)
        #expect(viewModel.terminationError == .stillRunning)
        #expect(viewModel.offerForceQuit)
        #expect(viewModel.lastError?.contains("可以强制结束") == true)
        #expect(viewModel.processes.count == 1)
    }

    @Test("切换选中进程时清除终止错误")
    func changingSelectionClearsTerminationError() async throws {
        let termination = RecordingTerminationService(result: .permissionDenied)
        let second = RunningProcess.appFixture(pid: 4_243)
        let viewModel = await ActivityMonitorViewModel.fixture(
            aiService: RecordingAIService(),
            terminationService: termination,
            processes: [.appFixture(), second]
        )
        let process = try #require(viewModel.processes.first)
        await viewModel.requestTermination(process)
        #expect(viewModel.lastError?.contains("无权限") == true)
        viewModel.selectedProcess = second
        #expect(viewModel.lastError == nil)
        #expect(viewModel.terminationError == nil)
        #expect(!viewModel.offerForceQuit)
    }

    @Test("进程获取器把无权限和已退出交给界面，受保护进程不发信号")
    func fetcherReportsSignalResultsWithoutCollapsingThem() async {
        let identity = ProcessIdentity(
            pid: 99,
            executablePath: "/bin/echo",
            startTimeTicks: 5
        )
        let denied = CountingSignalSender(result: .permissionDenied)
        let deniedFetcher = ProcessFetcher(
            shell: UnavailableShellExecutor(),
            terminationGuard: ProcessTerminationGuard(
                currentPID: 300,
                helperBundleIdentifiers: [],
                resolver: FixedProcessResolver(identity: identity),
                sender: denied
            )
        )
        let process = RunningProcess.appFixture(pid: 99, path: "/bin/echo", identity: identity)
        #expect(await deniedFetcher.terminate(process, force: false) == .permissionDenied)
        #expect(denied.count == 1)

        let gone = CountingSignalSender(result: .noSuchProcess)
        let goneFetcher = ProcessFetcher(
            shell: UnavailableShellExecutor(),
            terminationGuard: ProcessTerminationGuard(
                currentPID: 300,
                helperBundleIdentifiers: [],
                resolver: FixedProcessResolver(identity: identity),
                sender: gone
            )
        )
        #expect(await goneFetcher.terminate(process, force: false) == .processExited)

        let protected = CountingSignalSender(result: .sent)
        let protectedFetcher = ProcessFetcher(
            shell: UnavailableShellExecutor(),
            terminationGuard: ProcessTerminationGuard(
                currentPID: 99,
                helperBundleIdentifiers: [],
                resolver: FixedProcessResolver(identity: identity),
                sender: protected
            )
        )
        #expect(await protectedFetcher.terminate(process, force: true) == .protectedProcess)
        #expect(protected.count == 0)
    }
}

private struct FixedProcessResolver: ProcessExecutableResolving {
    let identity: ProcessIdentity

    func identity(for pid: Int32) async throws -> ProcessIdentity {
        identity
    }
}

private final class CountingSignalSender: ProcessSignalSending, @unchecked Sendable {
    let result: ProcessSignalResult
    private(set) var count = 0

    init(result: ProcessSignalResult) {
        self.result = result
    }

    func send(_ signal: Int32, to pid: Int32) -> Bool {
        count += 1
        return result == .sent
    }

    func sendReporting(_ signal: Int32, to pid: Int32) -> ProcessSignalResult {
        count += 1
        return result
    }
}

private actor GatedAnalysisService: AIAnalysisServing {
    private struct Pending {
        let subjectIDs: [String]
        let continuation: CheckedContinuation<[String: AIAssessmentState], Never>
    }

    private var pending: [Pending] = []
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func state(for subject: AIAssessmentSubject) async throws -> AIAssessmentState {
        .notAnalyzed
    }

    func states(for subjects: [AIAssessmentSubject]) async -> [String: AIAssessmentState] {
        Dictionary(uniqueKeysWithValues: subjects.map { ($0.subjectID, AIAssessmentState.notAnalyzed) })
    }

    func analyze(
        _ subjects: [AIAssessmentSubject],
        forceRefresh: Bool,
        caller: String
    ) async -> [String: AIAssessmentState] {
        await withCheckedContinuation { continuation in
            pending.append(Pending(subjectIDs: subjects.map(\.subjectID), continuation: continuation))
            let ready = waiters.filter { pending.count >= $0.0 }
            waiters.removeAll { pending.count >= $0.0 }
            ready.forEach { $0.1.resume() }
        }
    }

    func cancelCurrentAnalysis(caller: String) async {}

    func waitForPending(_ count: Int) async {
        if pending.count >= count { return }
        await withCheckedContinuation { continuation in
            waiters.append((count, continuation))
        }
    }

    func releaseNext(state: AIAssessmentState) {
        guard !pending.isEmpty else { return }
        let next = pending.removeFirst()
        next.continuation.resume(returning: Dictionary(
            uniqueKeysWithValues: next.subjectIDs.map { ($0, state) }
        ))
    }
}
