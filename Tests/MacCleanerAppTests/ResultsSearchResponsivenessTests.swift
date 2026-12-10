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

private actor ControlledResultSearchIndexPublisher: ResultSearchIndexServing {
    private let index: ResultSearchIndex
    private let blockedGenerations: Set<UInt64>
    private let blockedUpsertCalls: Set<Int>
    private var startedGenerations: Set<UInt64> = []
    private var finishedGenerations: Set<UInt64> = []
    private var startedWaiters: [(UInt64, CheckedContinuation<Void, Never>)] = []
    private var finishedWaiters: [(UInt64, CheckedContinuation<Void, Never>)] = []
    private var releaseContinuations: [UInt64: CheckedContinuation<Void, Never>] = [:]
    private var upsertCallCount = 0
    private var startedUpsertCalls: Set<Int> = []
    private var upsertStartedWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var upsertReleaseContinuations: [Int: CheckedContinuation<Void, Never>] = [:]

    init(
        index: ResultSearchIndex = ResultSearchIndex(),
        blockedGenerations: Set<UInt64> = [],
        blockedUpsertCalls: Set<Int> = []
    ) {
        self.index = index
        self.blockedGenerations = blockedGenerations
        self.blockedUpsertCalls = blockedUpsertCalls
    }

    func beginFullBuild(generation: UInt64) async {
        await index.beginFullBuild(generation: generation)
    }

    func replaceAll(_ documents: [SearchDocument], generation: UInt64) async -> Bool {
        startedGenerations.insert(generation)
        resumeStartedWaiters()
        if blockedGenerations.contains(generation) {
            await withCheckedContinuation { releaseContinuations[generation] = $0 }
        }
        let accepted = await index.replaceAll(documents, generation: generation)
        finishedGenerations.insert(generation)
        resumeFinishedWaiters()
        return accepted
    }

    func beginIncrementalUpdate(
        ids: [String]
    ) async -> [String: ResultSearchIndex.IncrementalToken] {
        await index.beginIncrementalUpdate(ids: ids)
    }

    func upsertIfCurrent(
        _ updates: [ResultSearchIndex.IncrementalUpdate]
    ) async -> ResultSearchIndex.IncrementalUpsertResult {
        upsertCallCount += 1
        let call = upsertCallCount
        let result = await index.upsertIfCurrent(updates)
        startedUpsertCalls.insert(call)
        resumeUpsertStartedWaiters()
        if blockedUpsertCalls.contains(call) {
            await withCheckedContinuation { upsertReleaseContinuations[call] = $0 }
        }
        return result
    }

    func searchIDs(_ query: ResultSearchQuery) async -> [String] {
        await index.searchIDs(query)
    }

    var metrics: ResultSearchIndex.Metrics {
        get async { await index.metrics }
    }

    func waitUntilPublishStarted(generation: UInt64) async {
        guard !startedGenerations.contains(generation) else { return }
        await withCheckedContinuation { startedWaiters.append((generation, $0)) }
    }

    func waitUntilPublishFinished(generation: UInt64) async {
        guard !finishedGenerations.contains(generation) else { return }
        await withCheckedContinuation { finishedWaiters.append((generation, $0)) }
    }

    func release(generation: UInt64) {
        releaseContinuations.removeValue(forKey: generation)?.resume()
    }

    func waitUntilUpsertStarted(call: Int) async {
        guard !startedUpsertCalls.contains(call) else { return }
        await withCheckedContinuation { upsertStartedWaiters.append((call, $0)) }
    }

    func releaseUpsert(call: Int) {
        upsertReleaseContinuations.removeValue(forKey: call)?.resume()
    }

    private func resumeStartedWaiters() {
        var pending: [(UInt64, CheckedContinuation<Void, Never>)] = []
        for waiter in startedWaiters {
            if startedGenerations.contains(waiter.0) {
                waiter.1.resume()
            } else {
                pending.append(waiter)
            }
        }
        startedWaiters = pending
    }

    private func resumeFinishedWaiters() {
        var pending: [(UInt64, CheckedContinuation<Void, Never>)] = []
        for waiter in finishedWaiters {
            if finishedGenerations.contains(waiter.0) {
                waiter.1.resume()
            } else {
                pending.append(waiter)
            }
        }
        finishedWaiters = pending
    }

    private func resumeUpsertStartedWaiters() {
        var pending: [(Int, CheckedContinuation<Void, Never>)] = []
        for waiter in upsertStartedWaiters {
            if startedUpsertCalls.contains(waiter.0) {
                waiter.1.resume()
            } else {
                pending.append(waiter)
            }
        }
        upsertStartedWaiters = pending
    }
}

private actor ControlledInFlightAIService: AIAnalysisServing {
    private let result: AIAssessment
    private var requestStarted = false
    private var requestStartedWaiters: [CheckedContinuation<Void, Never>] = []
    private var responseContinuation: CheckedContinuation<Void, Never>?
    private(set) var analysisCallCount = 0
    private(set) var cancelCallCount = 0

    init(result: AIAssessment) {
        self.result = result
    }

    func state(for subject: AIAssessmentSubject) -> AIAssessmentState {
        .notAnalyzed
    }

    func states(for subjects: [AIAssessmentSubject]) -> [String: AIAssessmentState] {
        Dictionary(uniqueKeysWithValues: subjects.map { ($0.subjectID, .notAnalyzed) })
    }

    func analyze(
        _ subjects: [AIAssessmentSubject],
        forceRefresh: Bool,
        caller: String
    ) async -> [String: AIAssessmentState] {
        analysisCallCount += 1
        requestStarted = true
        for waiter in requestStartedWaiters {
            waiter.resume()
        }
        requestStartedWaiters.removeAll()
        await withCheckedContinuation { responseContinuation = $0 }
        return Dictionary(uniqueKeysWithValues: subjects.map { ($0.subjectID, .fresh(result)) })
    }

    func cancelCurrentAnalysis(caller: String) {
        cancelCallCount += 1
    }

    func waitUntilRequestStarted() async {
        guard !requestStarted else { return }
        await withCheckedContinuation { requestStartedWaiters.append($0) }
    }

    func releaseResponse() {
        responseContinuation?.resume()
        responseContinuation = nil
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

    @Test("已有筛选子集时当前 refresh 失败恢复全量且 retry 重用最新查询")
    func failedRefreshRestoresFullListBeforeRetry() async {
        let builder = ControlledResultSearchDocumentBuilder(failingCalls: [2])
        let viewModel = makeViewModel(builder: builder)
        await viewModel.waitForSearchIndexBuildForTesting()
        viewModel.searchText = "cache-b"
        await viewModel.updateSearchResultsImmediatelyForTesting()
        #expect(viewModel.visibleItems.map(\.path) == ["/tmp/cache-b"])

        await viewModel.refreshSearchIndex()

        #expect(!viewModel.isSearchIndexReady)
        #expect(viewModel.visibleItems.map(\.id) == viewModel.allItems.map(\.id))

        await viewModel.refreshSearchIndex()

        #expect(viewModel.isSearchIndexReady)
        #expect(viewModel.visibleItems.map(\.path) == ["/tmp/cache-b"])
        let indexMetrics = await viewModel.searchIndexMetricsForTesting()
        #expect(indexMetrics.fullBuildCount == 2)
    }

    @Test("被更新 generation 取消的旧 refresh 不回写已提交筛选结果")
    func cancelledBuildCannotOverwriteRetry() async {
        let builder = ControlledResultSearchDocumentBuilder(blockedCalls: [2])
        let viewModel = makeViewModel(builder: builder)
        await viewModel.waitForSearchIndexBuildForTesting()
        viewModel.searchText = "cache-b"
        await viewModel.updateSearchResultsImmediatelyForTesting()

        let staleRefresh = Task { @MainActor in await viewModel.refreshSearchIndex() }
        await builder.waitUntilStarted(2)
        let retry = Task { @MainActor in await viewModel.refreshSearchIndex() }
        await retry.value
        #expect(viewModel.isSearchIndexReady)
        #expect(viewModel.visibleItems.map(\.path) == ["/tmp/cache-b"])

        await builder.release(call: 2)
        await staleRefresh.value
        await builder.waitUntilFinished(2)

        let indexMetrics = await viewModel.searchIndexMetricsForTesting()
        #expect(viewModel.isSearchIndexReady)
        #expect(viewModel.visibleItems.map(\.path) == ["/tmp/cache-b"])
        #expect(viewModel.searchPipelineMetricsForTesting.documentBuildCount == 3)
        #expect(indexMetrics.fullBuildCount == 2)
    }

    @Test("旧 build 已到 publish 边界也不能在新 snapshot 后覆盖 actor index")
    func olderPublishCannotOverwriteNewerSnapshot() async throws {
        let index = ResultSearchIndex()
        let publisher = ControlledResultSearchIndexPublisher(
            index: index,
            blockedGenerations: [1]
        )
        let builder = ControlledResultSearchDocumentBuilder()
        let viewModel = makeViewModel(
            builder: builder,
            searchIndex: publisher
        )
        await publisher.waitUntilPublishStarted(generation: 1)
        let item = try #require(viewModel.allItems.first)
        let latest = try AIAssessment.fixture(summary: "latest-published-token")
        viewModel.assessmentStates[item.id] = .cached(latest)

        await viewModel.refreshSearchIndex()
        #expect(viewModel.isSearchIndexReady)
        viewModel.searchText = "latest-published-token"
        await viewModel.updateSearchResultsImmediatelyForTesting()
        #expect(viewModel.visibleItems.map(\.id) == [item.id])

        await publisher.release(generation: 1)
        await publisher.waitUntilPublishFinished(generation: 1)
        await viewModel.updateSearchResultsImmediatelyForTesting()

        let metrics = await index.metrics
        #expect(viewModel.isSearchIndexReady)
        #expect(viewModel.visibleItems.map(\.id) == [item.id])
        #expect(metrics.fullBuildCount == 1)
        #expect(metrics.documentNormalizationCount == viewModel.allItems.count)
    }

    @Test("新 generation 构建失败后也不会重新接受已到 publish 边界的旧 build")
    func failedNewerBuildStillInvalidatesOlderPublish() async {
        let index = ResultSearchIndex()
        let publisher = ControlledResultSearchIndexPublisher(
            index: index,
            blockedGenerations: [1]
        )
        let builder = ControlledResultSearchDocumentBuilder(failingCalls: [2])
        let viewModel = makeViewModel(
            builder: builder,
            searchIndex: publisher
        )
        await publisher.waitUntilPublishStarted(generation: 1)

        await viewModel.refreshSearchIndex()
        #expect(!viewModel.isSearchIndexReady)
        #expect(viewModel.visibleItems.map(\.id) == viewModel.allItems.map(\.id))

        await publisher.release(generation: 1)
        await publisher.waitUntilPublishFinished(generation: 1)

        let metrics = await index.metrics
        let ids = await index.allIDs
        #expect(!viewModel.isSearchIndexReady)
        #expect(viewModel.visibleItems.map(\.id) == viewModel.allItems.map(\.id))
        #expect(ids.isEmpty)
        #expect(metrics.fullBuildCount == 0)
        #expect(metrics.documentNormalizationCount == 0)
    }

    @Test("进行中的 assessment full build 完成后增量状态仍最终生效")
    func staleAssessmentBuildCannotOverwriteNewerState() async throws {
        let builder = ControlledResultSearchDocumentBuilder(blockedCalls: [2])
        let ai = RecordingAIService()
        let viewModel = makeViewModel(builder: builder, aiService: ai)
        await viewModel.waitForSearchIndexBuildForTesting()
        let item = try #require(viewModel.allItems.first)
        let subject = try AIAssessmentSubjectFactory().cleanupSubject(for: item)
        let old = try AIAssessment.fixture(summary: "old-assessment-token")
        let new = try AIAssessment.fixture(summary: "new-assessment-token")
        viewModel.assessmentStates[item.id] = .cached(old)

        let oldRefresh = Task { @MainActor in await viewModel.refreshSearchIndex() }
        await builder.waitUntilStarted(2)
        await ai.setState(.cached(new), for: subject.subjectID)
        let newSync = Task { @MainActor in await viewModel.loadCachedAssessments() }

        await builder.release(call: 2)
        await oldRefresh.value
        await newSync.value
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
        #expect(indexMetrics.batchUpsertCount == 1)
    }

    @Test("single analyze 阻塞在 pre-network upsert 后取消则不请求或回写")
    func cancelledSingleAnalyzeDoesNotResumeAfterRefresh() async throws {
        let publisher = ControlledResultSearchIndexPublisher(blockedUpsertCalls: [1])
        let builder = ControlledResultSearchDocumentBuilder()
        let old = try AIAssessment.fixture(summary: "single-old")
        let ai = RecordingAIService(result: try AIAssessment.fixture(summary: "single-new"))
        let viewModel = makeViewModel(builder: builder, aiService: ai, searchIndex: publisher)
        await viewModel.waitForSearchIndexBuildForTesting()
        let item = try #require(viewModel.allItems.first)
        viewModel.assessmentStates[item.id] = .cached(old)
        viewModel.toggleItem(item)
        let selection = viewModel.selectedItemIDs

        let analysis = Task { @MainActor in await viewModel.analyzeItem(item) }
        await publisher.waitUntilUpsertStarted(call: 1)
        await viewModel.cancelAIAnalysis()

        await publisher.releaseUpsert(call: 1)
        await analysis.value

        #expect(await ai.analysisCallCount == 0)
        #expect(await ai.cancelCallCount == 1)
        #expect(viewModel.assessmentStates[item.id] == .cached(old))
        #expect(viewModel.selectedItemIDs == selection)
    }

    @Test("cancel 自身增量同步被阻塞时 service cancel 已立即送达")
    func cancellationReachesServiceBeforeSearchRefreshCompletes() async throws {
        let publisher = ControlledResultSearchIndexPublisher(blockedUpsertCalls: [1])
        let builder = ControlledResultSearchDocumentBuilder()
        let old = try AIAssessment.fixture(summary: "cancel-stable-token")
        let ai = RecordingAIService(result: try AIAssessment.fixture(summary: "cancel-late-token"))
        let viewModel = makeViewModel(builder: builder, aiService: ai, searchIndex: publisher)
        await viewModel.waitForSearchIndexBuildForTesting()
        let item = try #require(viewModel.allItems.first)
        viewModel.assessmentStates[item.id] = .cached(old)
        viewModel.toggleItem(item)
        let selection = viewModel.selectedItemIDs

        viewModel.assessmentStates[item.id] = .loading(previous: old)
        let cancellation = Task { @MainActor in await viewModel.cancelAIAnalysis() }
        await publisher.waitUntilUpsertStarted(call: 1)

        #expect(await ai.cancelCallCount == 1)
        #expect(viewModel.assessmentStates[item.id] == .cached(old))
        #expect(viewModel.selectedItemIDs == selection)

        await publisher.releaseUpsert(call: 1)
        await cancellation.value
        #expect(viewModel.isSearchIndexReady)
        viewModel.searchText = "cancel-stable-token"
        await viewModel.updateSearchResultsImmediatelyForTesting()
        #expect(viewModel.visibleItems.map(\.id) == [item.id])

        #expect(await ai.analysisCallCount == 0)
        #expect(viewModel.assessmentStates[item.id] == .cached(old))
        #expect(viewModel.selectedItemIDs == selection)
    }

    @Test("in-flight AI 迟到响应不覆盖取消后的 assessment、搜索或选择")
    func lateInFlightResponseCannotOverwriteCancelledState() async throws {
        let old = try AIAssessment.fixture(summary: "inflight-stable-token")
        let ai = ControlledInFlightAIService(
            result: try AIAssessment.fixture(summary: "inflight-late-token")
        )
        let viewModel = makeViewModel(
            builder: ControlledResultSearchDocumentBuilder(),
            aiService: ai
        )
        await viewModel.waitForSearchIndexBuildForTesting()
        let item = try #require(viewModel.allItems.first)
        viewModel.assessmentStates[item.id] = .cached(old)
        await viewModel.refreshSearchIndex()
        viewModel.toggleItem(item)
        let selection = viewModel.selectedItemIDs
        viewModel.searchText = "inflight-stable-token"
        await viewModel.updateSearchResultsImmediatelyForTesting()
        #expect(viewModel.visibleItems.map(\.id) == [item.id])

        let analysis = Task { @MainActor in await viewModel.analyzeItem(item) }
        await ai.waitUntilRequestStarted()
        #expect(await ai.analysisCallCount == 1)

        await viewModel.cancelAIAnalysis()
        let metricsBeforeLateResponse = await viewModel.searchIndexMetricsForTesting()
        #expect(await ai.cancelCallCount == 1)
        #expect(viewModel.assessmentStates[item.id] == .cached(old))
        #expect(viewModel.visibleItems.map(\.id) == [item.id])
        #expect(viewModel.selectedItemIDs == selection)

        await ai.releaseResponse()
        await analysis.value

        let metricsAfterLateResponse = await viewModel.searchIndexMetricsForTesting()
        #expect(viewModel.assessmentStates[item.id] == .cached(old))
        #expect(metricsAfterLateResponse.fullBuildCount == metricsBeforeLateResponse.fullBuildCount)
        viewModel.searchText = "inflight-late-token"
        await viewModel.updateSearchResultsImmediatelyForTesting()
        #expect(viewModel.visibleItems.isEmpty)
        viewModel.searchText = "inflight-stable-token"
        await viewModel.updateSearchResultsImmediatelyForTesting()
        #expect(viewModel.visibleItems.map(\.id) == [item.id])
        #expect(viewModel.selectedItemIDs == selection)
    }

    @Test("reanalyze 阻塞在 pre-network upsert 后取消则不请求或回写")
    func cancelledReanalyzeDoesNotResumeAfterRefresh() async throws {
        let publisher = ControlledResultSearchIndexPublisher(blockedUpsertCalls: [1])
        let builder = ControlledResultSearchDocumentBuilder()
        let old = try AIAssessment.fixture(summary: "reanalyze-old")
        let ai = RecordingAIService(result: try AIAssessment.fixture(summary: "reanalyze-new"))
        let viewModel = makeViewModel(builder: builder, aiService: ai, searchIndex: publisher)
        await viewModel.waitForSearchIndexBuildForTesting()
        let item = try #require(viewModel.allItems.first)
        viewModel.assessmentStates[item.id] = .cached(old)
        viewModel.toggleItem(item)
        let selection = viewModel.selectedItemIDs

        let analysis = Task { @MainActor in await viewModel.reanalyzeItem(item) }
        await publisher.waitUntilUpsertStarted(call: 1)
        await viewModel.cancelAIAnalysis()

        await publisher.releaseUpsert(call: 1)
        await analysis.value

        #expect(await ai.analysisCallCount == 0)
        #expect(await ai.cancelCallCount == 1)
        #expect(viewModel.assessmentStates[item.id] == .cached(old))
        #expect(viewModel.selectedItemIDs == selection)
    }

    @Test("batch analyze 阻塞在 pre-network upsert 后取消则不请求或回写")
    func cancelledBatchAnalyzeDoesNotResumeAfterRefresh() async throws {
        let publisher = ControlledResultSearchIndexPublisher(blockedUpsertCalls: [1])
        let builder = ControlledResultSearchDocumentBuilder()
        let ai = RecordingAIService(result: try AIAssessment.fixture(summary: "batch-new"))
        let viewModel = makeViewModel(builder: builder, aiService: ai, searchIndex: publisher)
        await viewModel.waitForSearchIndexBuildForTesting()
        for item in viewModel.allItems {
            viewModel.assessmentStates[item.id] = .notAnalyzed
        }
        let selected = try #require(viewModel.allItems.first)
        viewModel.toggleItem(selected)
        let selection = viewModel.selectedItemIDs

        let analysis = Task { @MainActor in await viewModel.analyzeMissingItems() }
        await publisher.waitUntilUpsertStarted(call: 1)
        await viewModel.cancelAIAnalysis()

        await publisher.releaseUpsert(call: 1)
        await analysis.value

        #expect(await ai.analysisCallCount == 0)
        #expect(await ai.cancelCallCount == 1)
        #expect(!viewModel.isBatchAnalyzing)
        #expect(viewModel.batchAnalyzingItemIDs.isEmpty)
        #expect(viewModel.assessmentStates.values.allSatisfy { $0 == .notAnalyzed })
        #expect(viewModel.selectedItemIDs == selection)
    }

    private func makeViewModel(
        items: [CleanableItem]? = nil,
        builder: any ResultSearchDocumentBuilding,
        aiService: any AIAnalysisServing = RecordingAIService(),
        searchIndex: any ResultSearchIndexServing = ResultSearchIndex()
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
            searchIndex: searchIndex,
            searchDocumentBuilder: builder
        )
    }
}
