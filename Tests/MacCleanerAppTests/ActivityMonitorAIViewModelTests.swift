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

extension ActivityMonitorViewModel {
    static func fixture(
        aiService: RecordingAIService,
        terminationService: RecordingTerminationService = RecordingTerminationService(),
        processes: [RunningProcess] = [.appFixture()]
    ) async -> ActivityMonitorViewModel {
        let viewModel = ActivityMonitorViewModel(
            fetcher: StubProcessListFetcher(processes: processes),
            terminationService: terminationService,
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
