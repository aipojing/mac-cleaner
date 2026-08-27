import Foundation
import Testing
import MacCleanerCore
@testable import DevClean

private enum ControlledDocumentBuilderError: Error {
    case requestedFailure
}

private actor ControlledResultSearchDocumentBuilder: ResultSearchDocumentBuilding {
    private let blockedCalls: Set<Int>
    private let failingCalls: Set<Int>
    private var callCount = 0
    private var startedWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var finishedCalls: Set<Int> = []
    private var finishedWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var releaseContinuations: [Int: CheckedContinuation<Void, Never>] = [:]
    private let factory = SearchDocumentFactory()

    init(blockedCalls: Set<Int> = [], failingCalls: Set<Int> = []) {
        self.blockedCalls = blockedCalls
        self.failingCalls = failingCalls
    }

    func makeDocuments(
        items: [CleanableItem],
        assessmentStates: [UUID: AIAssessmentState]
    ) async throws -> [SearchDocument] {
        callCount += 1
        let call = callCount
        resumeStartedWaiters()
        defer {
            finishedCalls.insert(call)
            resumeFinishedWaiters()
        }

        if blockedCalls.contains(call) {
            await withCheckedContinuation { releaseContinuations[call] = $0 }
        }
        try Task.checkCancellation()
        if failingCalls.contains(call) {
            throw ControlledDocumentBuilderError.requestedFailure
        }
        return items.map {
            factory.makeDocument(item: $0, assessmentState: assessmentStates[$0.id])
        }
    }

    func waitUntilStarted(_ expectedCallCount: Int) async {
        guard callCount < expectedCallCount else { return }
        await withCheckedContinuation { startedWaiters.append((expectedCallCount, $0)) }
    }

    func waitUntilFinished(_ call: Int) async {
        guard !finishedCalls.contains(call) else { return }
        await withCheckedContinuation { finishedWaiters.append((call, $0)) }
    }

    func release(call: Int) {
        releaseContinuations.removeValue(forKey: call)?.resume()
    }

    private func resumeStartedWaiters() {
        var pending: [(Int, CheckedContinuation<Void, Never>)] = []
        for waiter in startedWaiters {
            if callCount >= waiter.0 {
                waiter.1.resume()
            } else {
                pending.append(waiter)
            }
        }
        startedWaiters = pending
    }

    private func resumeFinishedWaiters() {
        var pending: [(Int, CheckedContinuation<Void, Never>)] = []
        for waiter in finishedWaiters {
            if finishedCalls.contains(waiter.0) {
                waiter.1.resume()
            } else {
                pending.append(waiter)
            }
        }
        finishedWaiters = pending
    }
}

@MainActor
@Suite("Results search responsiveness")
struct ResultsSearchResponsivenessTests {
    @Test("初始化立即展示全部条目且受控 10000 文档构建不阻塞 MainActor")
    func initialBuildDoesNotBlockMainActor() async {
        let items = (0..<10_000).map { index in
            CleanableItem.appFixture(
                path: "/tmp/cache-\(index)",
                displayName: "缓存 \(index)",
                fileIdentity: nil
            )
        }
        let builder = ControlledResultSearchDocumentBuilder(blockedCalls: [1])
        let viewModel = makeViewModel(items: items, builder: builder)
        await builder.waitUntilStarted(1)

        #expect(viewModel.visibleItems.map(\.id) == items.map(\.id))
        #expect(!viewModel.isSearchIndexReady)
        var heartbeatRan = false
        await Task { @MainActor in heartbeatRan = true }.value
        #expect(heartbeatRan)

        await builder.release(call: 1)
        await viewModel.waitForSearchIndexBuildForTesting()
        #expect(viewModel.isSearchIndexReady)
    }

    @Test("初始文档、ID lookup 和 index replace 各构建一次并被查询复用")
    func initialBuildAndLookupHappenOnce() async {
        let builder = ControlledResultSearchDocumentBuilder()
        let viewModel = makeViewModel(builder: builder)
        await viewModel.waitForSearchIndexBuildForTesting()

        let initialPipeline = viewModel.searchPipelineMetricsForTesting
        let initialIndex = await viewModel.searchIndexMetricsForTesting()
        #expect(initialPipeline.documentBuildCount == 1)
        #expect(initialPipeline.itemLookupBuildCount == 1)
        #expect(initialIndex.fullBuildCount == 1)

        viewModel.searchText = "cache"
        await viewModel.updateSearchResultsImmediatelyForTesting()
        viewModel.sortMode = .size
        await viewModel.updateSearchResultsImmediatelyForTesting()

        let afterPipeline = viewModel.searchPipelineMetricsForTesting
        let afterIndex = await viewModel.searchIndexMetricsForTesting()
        #expect(afterPipeline.documentBuildCount == 1)
        #expect(afterPipeline.itemLookupBuildCount == 1)
        #expect(afterIndex.fullBuildCount == 1)
    }

    @Test("ready 前的最新查询不做同步 fallback，构建完成后自动应用")
    func queryBeforeReadinessUsesNoSynchronousFallback() async {
        let builder = ControlledResultSearchDocumentBuilder(blockedCalls: [1])
        let viewModel = makeViewModel(builder: builder)
        await builder.waitUntilStarted(1)

        viewModel.searchText = "cache-b"

        #expect(viewModel.visibleItems.count == 2)
        #expect(viewModel.searchPipelineMetricsForTesting.documentBuildCount == 1)
        #expect(viewModel.searchPipelineMetricsForTesting.itemLookupBuildCount == 1)

        await builder.release(call: 1)
        await viewModel.waitForSearchIndexBuildForTesting()
        #expect(viewModel.visibleItems.map(\.path) == ["/tmp/cache-b"])
    }

    @Test("构建失败保留全量列表且 refresh 可成功重试")
    func failedBuildCanRetryWithoutFallback() async {
        let builder = ControlledResultSearchDocumentBuilder(failingCalls: [1])
        let viewModel = makeViewModel(builder: builder)
        await builder.waitUntilFinished(1)
        await viewModel.waitForSearchIndexBuildForTesting()

        #expect(!viewModel.isSearchIndexReady)
        #expect(viewModel.visibleItems.count == 2)
        #expect(viewModel.searchPipelineMetricsForTesting.documentBuildCount == 1)

        await viewModel.refreshSearchIndex()

        let indexMetrics = await viewModel.searchIndexMetricsForTesting()
        #expect(viewModel.isSearchIndexReady)
        #expect(viewModel.visibleItems.count == 2)
        #expect(viewModel.searchPipelineMetricsForTesting.documentBuildCount == 2)
        #expect(indexMetrics.fullBuildCount == 1)
    }

    @Test("refresh 取消旧构建且旧 snapshot 不覆盖 retry")
    func cancelledBuildCannotOverwriteRetry() async {
        let builder = ControlledResultSearchDocumentBuilder(blockedCalls: [1, 2])
        let viewModel = makeViewModel(builder: builder)
        await builder.waitUntilStarted(1)

        let retry = Task { @MainActor in await viewModel.refreshSearchIndex() }
        await builder.waitUntilStarted(2)
        #expect(!viewModel.isSearchIndexReady)
        #expect(viewModel.visibleItems.count == 2)

        await builder.release(call: 2)
        await retry.value
        await builder.release(call: 1)
        await builder.waitUntilFinished(1)

        let indexMetrics = await viewModel.searchIndexMetricsForTesting()
        #expect(viewModel.isSearchIndexReady)
        #expect(viewModel.searchPipelineMetricsForTesting.documentBuildCount == 2)
        #expect(indexMetrics.fullBuildCount == 1)
    }

    @Test("旧 assessment full build 不覆盖更新状态且缓存文本仍可搜索")
    func staleAssessmentBuildCannotOverwriteNewerState() async throws {
        let builder = ControlledResultSearchDocumentBuilder(blockedCalls: [2])
        let ai = RecordingAIService()
        let viewModel = makeViewModel(builder: builder, aiService: ai)
        await viewModel.waitForSearchIndexBuildForTesting()
        let item = try #require(viewModel.allItems.first)
        let subject = try AIAssessmentSubjectFactory().cleanupSubject(for: item)
        let old = try AIAssessment.fixture(summary: "old-assessment-token")
        let new = try AIAssessment.fixture(summary: "new-assessment-token")
        await ai.setState(.cached(old), for: subject.subjectID)

        let oldRefresh = Task { @MainActor in await viewModel.loadCachedAssessments() }
        await builder.waitUntilStarted(2)
        await ai.setState(.cached(new), for: subject.subjectID)
        await viewModel.loadCachedAssessments()

        await builder.release(call: 2)
        await oldRefresh.value
        await builder.waitUntilFinished(2)

        viewModel.searchText = "new-assessment-token"
        await viewModel.updateSearchResultsImmediatelyForTesting()
        #expect(viewModel.visibleItems.map(\.id) == [item.id])
        viewModel.searchText = "old-assessment-token"
        await viewModel.updateSearchResultsImmediatelyForTesting()
        #expect(viewModel.visibleItems.isEmpty)
        #expect(await ai.analysisCallCount == 0)
        let indexMetrics = await viewModel.searchIndexMetricsForTesting()
        #expect(indexMetrics.fullBuildCount == 2)
    }

    private func makeViewModel(
        items: [CleanableItem]? = nil,
        builder: any ResultSearchDocumentBuilding,
        aiService: RecordingAIService = RecordingAIService()
    ) -> ResultsViewModel {
        let items = items ?? [
            CleanableItem.appFixture(),
            CleanableItem.appFixture(
                path: "/tmp/cache-b",
                displayName: "缓存 B",
                fileIdentity: FileIdentity(device: 1, inode: 2, kind: .directory)
            ),
        ]
        return ResultsViewModel(
            results: [ScanResult(module: .developerCaches, items: items)],
            aiService: aiService,
            searchDocumentBuilder: builder
        )
    }
}
