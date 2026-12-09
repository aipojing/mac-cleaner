import Foundation
import Testing
import MacCleanerCore
@testable import DevClean

private struct ImmediateAIUpsertSearchDebouncer: ResultSearchDebouncing {
    func wait() async throws {}
}

private enum RecordedIndexMutation: Equatable, Sendable {
    case fullReplace
    case upsert
}

private actor RecordingAIUpsertSearchIndex: ResultSearchIndexServing {
    private let backing = ResultSearchIndex()
    private var upsertBatchesStorage: [[SearchDocument]] = []
    private var observedQueriesStorage: [ResultSearchQuery] = []
    private var queryCountByText: [String: Int] = [:]
    private var blockedQueryTexts: Set<String> = []
    private var queryStartedWaiters: [(String, CheckedContinuation<Void, Never>)] = []
    private var queryReleaseContinuations: [String: CheckedContinuation<Void, Never>] = [:]

    private var shouldBlockNextMutation = false
    private var blockedMutationStorage: RecordedIndexMutation?
    private var blockedMutationWaiters: [CheckedContinuation<RecordedIndexMutation, Never>] = []
    private var blockedMutationRelease: CheckedContinuation<Void, Never>?

    func beginFullBuild(generation: UInt64) async {
        await backing.beginFullBuild(generation: generation)
    }

    func replaceAll(_ documents: [SearchDocument], generation: UInt64) async -> Bool {
        await pauseIfRequested(for: .fullReplace)
        return await backing.replaceAll(documents, generation: generation)
    }

    func beginIncrementalUpdate(
        ids: [String]
    ) async -> [String: ResultSearchIndex.IncrementalToken] {
        await backing.beginIncrementalUpdate(ids: ids)
    }

    func upsertIfCurrent(
        _ updates: [ResultSearchIndex.IncrementalUpdate]
    ) async -> ResultSearchIndex.IncrementalUpsertResult {
        upsertBatchesStorage.append(updates.map(\.document))
        await pauseIfRequested(for: .upsert)
        return await backing.upsertIfCurrent(updates)
    }

    func searchIDs(_ query: ResultSearchQuery) async -> [String] {
        observedQueriesStorage.append(query)
        queryCountByText[query.text, default: 0] += 1
        let result = await backing.searchIDs(query)
        if blockedQueryTexts.remove(query.text) != nil {
            resumeQueryStartedWaiters(text: query.text)
            await withCheckedContinuation { queryReleaseContinuations[query.text] = $0 }
        }
        return result
    }

    var metrics: ResultSearchIndex.Metrics {
        get async { await backing.metrics }
    }

    var upsertBatches: [[SearchDocument]] {
        upsertBatchesStorage
    }

    var observedQueries: [ResultSearchQuery] {
        observedQueriesStorage
    }

    func resetRecordings() {
        upsertBatchesStorage.removeAll()
        observedQueriesStorage.removeAll()
        queryCountByText.removeAll()
    }

    func blockNextQuery(text: String) {
        blockedQueryTexts.insert(text)
    }

    func waitUntilQueryStarted(text: String) async {
        guard queryCountByText[text, default: 0] == 0 else { return }
        await withCheckedContinuation { queryStartedWaiters.append((text, $0)) }
    }

    func releaseQuery(text: String) {
        queryReleaseContinuations.removeValue(forKey: text)?.resume()
    }

    func blockNextMutation() {
        shouldBlockNextMutation = true
        blockedMutationStorage = nil
    }

    func waitUntilMutationBlocked() async -> RecordedIndexMutation {
        if let blockedMutationStorage { return blockedMutationStorage }
        return await withCheckedContinuation { blockedMutationWaiters.append($0) }
    }

    func releaseBlockedMutation() {
        blockedMutationRelease?.resume()
        blockedMutationRelease = nil
    }

    private func pauseIfRequested(for mutation: RecordedIndexMutation) async {
        guard shouldBlockNextMutation else { return }
        shouldBlockNextMutation = false
        blockedMutationStorage = mutation
        let waiters = blockedMutationWaiters
        blockedMutationWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: mutation)
        }
        await withCheckedContinuation { blockedMutationRelease = $0 }
    }

    private func resumeQueryStartedWaiters(text: String) {
        var pending: [(String, CheckedContinuation<Void, Never>)] = []
        for waiter in queryStartedWaiters {
            if waiter.0 == text {
                waiter.1.resume()
            } else {
                pending.append(waiter)
            }
        }
        queryStartedWaiters = pending
    }
}

private actor FailingOnceAIUpsertDocumentBuilder: ResultSearchDocumentBuilding {
    private var callCountStorage = 0
    private let factory = SearchDocumentFactory()

    func makeDocuments(
        items: [CleanableItem],
        assessmentStates: [UUID: AIAssessmentState]
    ) async throws -> [SearchDocument] {
        callCountStorage += 1
        if callCountStorage == 1 {
            throw AIUpsertTestError.initialBuildFailure
        }
        return items.map {
            factory.makeDocument(item: $0, assessmentState: assessmentStates[$0.id])
        }
    }

    var callCount: Int {
        callCountStorage
    }
}

private enum AIUpsertTestError: Error {
    case initialBuildFailure
}

private actor InFlightAIUpsertService: AIAnalysisServing {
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
        let waiters = requestStartedWaiters
        requestStartedWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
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
@Suite("Results search AI incremental upsert")
struct ResultsSearchAIUpsertTests {
    @Test("缓存 N 项只查一次状态并一次 batch upsert，AI 事实立即可查")
    func cachedAssessmentLoadUsesOneBatchUpsert() async throws {
        let items = makeItems(count: 3)
        var states: [String: AIAssessmentState] = [:]
        for (index, item) in items.enumerated() {
            let subject = try AIAssessmentSubjectFactory().cleanupSubject(for: item)
            states[subject.subjectID] = .cached(try AIAssessment.fixture(
                summary: "cached-\(index)-token",
                risk: .high,
                recommendation: .inspect
            ))
        }
        let ai = RecordingAIService(states: states)
        let index = RecordingAIUpsertSearchIndex()
        let viewModel = makeViewModel(items: items, aiService: ai, index: index)
        await finishInitialBuild(viewModel, index: index)

        await viewModel.loadCachedAssessments()

        let batches = await index.upsertBatches
        let metrics = await index.metrics
        #expect(await ai.stateLookupCount == 1)
        #expect(batches.count == 1)
        #expect(batches.first?.count == 3)
        #expect(batches.first?.allSatisfy { $0.assessmentStatus == .cached } == true)
        #expect(metrics.fullBuildCount == 1)
        #expect(metrics.batchUpsertCount == 1)
        #expect(metrics.documentNormalizationCount == 6)
        #expect(viewModel.searchPipelineMetricsForTesting.documentBuildCount == 1)

        viewModel.searchText = "cached-1-token"
        viewModel.selectedRisks = [.high]
        viewModel.selectedAssessmentStatuses = [.cached]
        await viewModel.updateSearchResultsImmediatelyForTesting()
        #expect(viewModel.visibleItems.map(\.id) == [items[1].id])
    }

    @Test("单项分析 loading 与 terminal 各 upsert 一项且不 full replace")
    func singleAnalysisUsesTwoOneDocumentUpserts() async throws {
        let items = makeItems(count: 2)
        let ai = RecordingAIService(result: try AIAssessment.fixture(summary: "single-terminal-token"))
        let index = RecordingAIUpsertSearchIndex()
        let viewModel = makeViewModel(items: items, aiService: ai, index: index)
        await finishInitialBuild(viewModel, index: index)
        viewModel.toggleItem(items[1])
        let selection = viewModel.selectedItemIDs

        await viewModel.analyzeItem(items[0])

        let batches = await index.upsertBatches
        let metrics = await index.metrics
        let loadingDocument = batches.first?.first
        let terminalDocument = batches.dropFirst().first?.first
        #expect(batches.map(\.count) == [1, 1])
        #expect(loadingDocument?.id == items[0].id.uuidString)
        #expect(loadingDocument?.assessmentStatus == .loading)
        #expect(terminalDocument?.assessmentStatus == .fresh)
        #expect(metrics.fullBuildCount == 1)
        #expect(metrics.batchUpsertCount == 2)
        #expect(viewModel.searchPipelineMetricsForTesting.documentBuildCount == 1)
        #expect(viewModel.selectedItemIDs == selection)
    }

    @Test("单项重查失败的两次 upsert 保留 previous 搜索事实并标记 failed")
    func failedReanalysisPreservesPreviousSearchFacts() async throws {
        let items = makeItems(count: 2)
        let old = try AIAssessment.fixture(
            summary: "reanalyze-stable-token",
            risk: .low,
            recommendation: .keep
        )
        let subject = try AIAssessmentSubjectFactory().cleanupSubject(for: items[0])
        let ai = RecordingAIService(
            states: [subject.subjectID: .cached(old)],
            refreshError: AIUpsertTestError.initialBuildFailure
        )
        let index = RecordingAIUpsertSearchIndex()
        let viewModel = makeViewModel(items: items, aiService: ai, index: index)
        await finishInitialBuild(viewModel, index: index)
        await viewModel.loadCachedAssessments()
        await index.resetRecordings()

        await viewModel.reanalyzeItem(items[0])

        let batches = await index.upsertBatches
        let metrics = await index.metrics
        let loadingDocument = batches.first?.first
        let failedDocument = batches.dropFirst().first?.first
        #expect(batches.map(\.count) == [1, 1])
        #expect(loadingDocument?.assessmentStatus == .loading)
        #expect(loadingDocument?.aiText?.contains("reanalyze-stable-token") == true)
        #expect(failedDocument?.assessmentStatus == .failed)
        #expect(failedDocument?.aiText?.contains("reanalyze-stable-token") == true)
        #expect(metrics.fullBuildCount == 1)
        #expect(viewModel.searchPipelineMetricsForTesting.documentBuildCount == 1)

        viewModel.searchText = "reanalyze-stable-token"
        viewModel.selectedAssessmentStatuses = [.failed]
        await viewModel.updateSearchResultsImmediatelyForTesting()
        #expect(viewModel.visibleItems.map(\.id) == [items[0].id])
    }

    @Test("批量分析 loading 与 terminal 各一次十项 upsert，不逐项发布")
    func batchAnalysisUsesTwoAtomicBatchUpserts() async throws {
        let items = makeItems(count: 12)
        let ai = RecordingAIService(result: try AIAssessment.fixture(summary: "batch-terminal-token"))
        let index = RecordingAIUpsertSearchIndex()
        let viewModel = makeViewModel(items: items, aiService: ai, index: index)
        await finishInitialBuild(viewModel, index: index)
        await viewModel.loadCachedAssessments()
        let baselineMetrics = await index.metrics
        await index.resetRecordings()

        await viewModel.analyzeMissingItems()

        let batches = await index.upsertBatches
        let metrics = await index.metrics
        #expect(batches.map(\.count) == [10, 10])
        #expect(batches.first?.allSatisfy { $0.assessmentStatus == .loading } == true)
        #expect(batches.dropFirst().first?.allSatisfy { $0.assessmentStatus == .fresh } == true)
        #expect(await ai.analyzedSubjectIDs.first?.count == 10)
        #expect(metrics.fullBuildCount == 1)
        #expect(metrics.batchUpsertCount == baselineMetrics.batchUpsertCount + 2)
        #expect(
            metrics.documentNormalizationCount
                == baselineMetrics.documentNormalizationCount + 20
        )
        #expect(viewModel.searchPipelineMetricsForTesting.documentBuildCount == 1)
    }

    @Test("取消先送达 service，再只 batch upsert 原 loading IDs")
    func cancellationPrecedesBlockedIncrementalSynchronization() async throws {
        let items = makeItems(count: 3)
        let previous = try AIAssessment.fixture(summary: "cancel-previous-token")
        let ai = RecordingAIService()
        let index = RecordingAIUpsertSearchIndex()
        let viewModel = makeViewModel(items: items, aiService: ai, index: index)
        await finishInitialBuild(viewModel, index: index)
        viewModel.assessmentStates[items[0].id] = .loading(previous: previous)
        viewModel.assessmentStates[items[1].id] = .loading(previous: nil)
        viewModel.assessmentStates[items[2].id] = .cached(previous)
        viewModel.isBatchAnalyzing = true
        viewModel.toggleItem(items[2])
        let selection = viewModel.selectedItemIDs
        await index.blockNextMutation()

        let cancellation = Task { @MainActor in await viewModel.cancelAIAnalysis() }
        let mutation = await index.waitUntilMutationBlocked()

        #expect(mutation == .upsert)
        #expect(await ai.cancelCallCount == 1)
        #expect(!viewModel.isBatchAnalyzing)
        #expect(viewModel.batchAnalyzingItemIDs.isEmpty)
        #expect(viewModel.assessmentStates[items[0].id] == .cached(previous))
        #expect(viewModel.assessmentStates[items[1].id] == .notAnalyzed)
        #expect(viewModel.assessmentStates[items[2].id] == .cached(previous))
        #expect(viewModel.selectedItemIDs == selection)

        await index.releaseBlockedMutation()
        await cancellation.value
        let batches = await index.upsertBatches
        #expect(batches.count == 1)
        #expect(Set(batches.first?.map(\.id) ?? []) == Set(items.prefix(2).map { $0.id.uuidString }))
    }

    @Test("同 ID 旧 loading 在 backing 前阻塞，取消缓存先提交后旧更新被 actor 拒绝")
    func cancelWinsAgainstOlderBlockedLoadingUpsert() async throws {
        let items = makeItems(count: 2)
        let previous = try AIAssessment.fixture(summary: "cancel-latest-token")
        let subject = try AIAssessmentSubjectFactory().cleanupSubject(for: items[0])
        let ai = RecordingAIService(states: [subject.subjectID: .cached(previous)])
        let index = RecordingAIUpsertSearchIndex()
        let viewModel = makeViewModel(items: items, aiService: ai, index: index)
        await finishInitialBuild(viewModel, index: index)
        await viewModel.loadCachedAssessments()
        let baselineMetrics = await index.metrics
        let baselineSearchGeneration = viewModel.searchGenerationForTesting
        await index.resetRecordings()
        await index.blockNextMutation()

        let analysis = Task { @MainActor in await viewModel.analyzeItem(items[0]) }
        #expect(await index.waitUntilMutationBlocked() == .upsert)

        await viewModel.cancelAIAnalysis()
        #expect(viewModel.assessmentStates[items[0].id] == .cached(previous))
        #expect(viewModel.searchGenerationForTesting == baselineSearchGeneration + 1)
        let metricsAfterCancel = await index.metrics
        #expect(metricsAfterCancel.batchUpsertCount == baselineMetrics.batchUpsertCount + 1)
        #expect(
            metricsAfterCancel.documentNormalizationCount
                == baselineMetrics.documentNormalizationCount + 1
        )

        await index.releaseBlockedMutation()
        await analysis.value
        let finalMetrics = await index.metrics
        #expect(finalMetrics == metricsAfterCancel)
        #expect(viewModel.searchGenerationForTesting == baselineSearchGeneration + 1)
        #expect((await index.upsertBatches).map(\.first?.assessmentStatus) == [.loading, .cached])

        viewModel.selectedAssessmentStatuses = [.loading]
        await viewModel.updateSearchResultsImmediatelyForTesting()
        #expect(viewModel.visibleItems.isEmpty)
        viewModel.selectedAssessmentStatuses = [.cached]
        await viewModel.updateSearchResultsImmediatelyForTesting()
        #expect(viewModel.visibleItems.map(\.id) == [items[0].id])
    }

    @Test("in-flight AI 响应在取消后迟到也不产生 terminal upsert")
    func lateInFlightResponseCannotPublishTerminalUpsert() async throws {
        let items = makeItems(count: 2)
        let old = try AIAssessment.fixture(summary: "inflight-stable-token")
        let ai = InFlightAIUpsertService(result: try AIAssessment.fixture(summary: "inflight-late-token"))
        let index = RecordingAIUpsertSearchIndex()
        let viewModel = makeViewModel(items: items, aiService: ai, index: index)
        await finishInitialBuild(viewModel, index: index)
        viewModel.assessmentStates[items[0].id] = .cached(old)
        viewModel.toggleItem(items[1])
        let selection = viewModel.selectedItemIDs

        let analysis = Task { @MainActor in await viewModel.analyzeItem(items[0]) }
        await ai.waitUntilRequestStarted()
        #expect((await index.upsertBatches).count == 1)

        await viewModel.cancelAIAnalysis()
        #expect((await index.upsertBatches).count == 2)
        #expect(await ai.cancelCallCount == 1)
        await ai.releaseResponse()
        await analysis.value

        let batches = await index.upsertBatches
        #expect(batches.count == 2)
        #expect(viewModel.assessmentStates[items[0].id] == .cached(old))
        #expect(viewModel.selectedItemIDs == selection)
        viewModel.searchText = "inflight-late-token"
        await viewModel.updateSearchResultsImmediatelyForTesting()
        #expect(viewModel.visibleItems.isEmpty)
    }

    @Test("terminal 状态已在 MainActor 提交后取消不丢失对应搜索同步")
    func cancellationAfterTerminalStateCommitKeepsSearchConsistent() async throws {
        let items = makeItems(count: 2)
        let ai = InFlightAIUpsertService(
            result: try AIAssessment.fixture(summary: "terminal-commit-token")
        )
        let index = RecordingAIUpsertSearchIndex()
        let viewModel = makeViewModel(items: items, aiService: ai, index: index)
        await finishInitialBuild(viewModel, index: index)
        viewModel.searchText = "terminal-commit-token"
        await viewModel.updateSearchResultsImmediatelyForTesting()
        #expect(viewModel.visibleItems.isEmpty)

        let analysis = Task { @MainActor in await viewModel.analyzeItem(items[0]) }
        await ai.waitUntilRequestStarted()
        await index.blockNextMutation()
        await ai.releaseResponse()
        #expect(await index.waitUntilMutationBlocked() == .upsert)
        #expect(viewModel.assessmentStates[items[0].id]?.assessment?.summary == "terminal-commit-token")

        await viewModel.cancelAIAnalysis()
        #expect(await ai.cancelCallCount == 1)
        await index.releaseBlockedMutation()
        await analysis.value
        await viewModel.waitForSearchToSettleForTesting()

        #expect((await index.upsertBatches).count == 2)
        #expect(viewModel.assessmentStates[items[0].id]?.assessment?.summary == "terminal-commit-token")
        #expect(viewModel.visibleItems.map(\.id) == [items[0].id])
    }

    @Test("AI upsert 立即推进 query generation，旧慢查询迟到不能覆盖")
    func aiUpsertInvalidatesBlockedOldQuery() async throws {
        let items = makeItems(count: 2)
        let ai = RecordingAIService(result: try AIAssessment.fixture(summary: "future-ai-token"))
        let index = RecordingAIUpsertSearchIndex()
        let viewModel = makeViewModel(items: items, aiService: ai, index: index)
        await finishInitialBuild(viewModel, index: index)
        await index.blockNextQuery(text: "future-ai-token")

        viewModel.searchText = "future-ai-token"
        let oldQuery = Task { @MainActor in await viewModel.updateSearchResultsImmediatelyForTesting() }
        await index.waitUntilQueryStarted(text: "future-ai-token")
        let generationBeforeAI = viewModel.searchGenerationForTesting

        await viewModel.analyzeItem(items[0])
        #expect(viewModel.searchGenerationForTesting >= generationBeforeAI + 2)
        #expect(viewModel.visibleItems.map(\.id) == [items[0].id])

        await index.releaseQuery(text: "future-ai-token")
        await oldQuery.value
        await viewModel.waitForSearchToSettleForTesting()
        #expect(viewModel.visibleItems.map(\.id) == [items[0].id])
        #expect((await index.metrics).fullBuildCount == 1)
    }

    @Test("新 AI 文本与筛选排序事实替换旧文档且立即生效")
    func updatedFactsDriveTextFiltersAndActionability() async throws {
        let items = makeItems(count: 2)
        let targetOld = try AIAssessment.fixture(
            summary: "obsolete-ai-token",
            risk: .low,
            recommendation: .keep,
            confidence: .low
        )
        let other = try AIAssessment.fixture(
            summary: "other-ai-token",
            risk: .low,
            recommendation: .keep,
            confidence: .low
        )
        let targetSubject = try AIAssessmentSubjectFactory().cleanupSubject(for: items[0])
        let otherSubject = try AIAssessmentSubjectFactory().cleanupSubject(for: items[1])
        let fresh = try AIAssessment.fixture(
            summary: "current-ai-token",
            risk: .critical,
            recommendation: .delete,
            confidence: .high
        )
        let ai = RecordingAIService(
            states: [
                targetSubject.subjectID: .cached(targetOld),
                otherSubject.subjectID: .cached(other),
            ],
            result: fresh
        )
        let index = RecordingAIUpsertSearchIndex()
        let viewModel = makeViewModel(items: items, aiService: ai, index: index)
        await finishInitialBuild(viewModel, index: index)
        await viewModel.loadCachedAssessments()
        await index.resetRecordings()

        await viewModel.reanalyzeItem(items[0])

        viewModel.searchText = "obsolete-ai-token"
        await viewModel.updateSearchResultsImmediatelyForTesting()
        #expect(viewModel.visibleItems.isEmpty)
        viewModel.searchText = "current-ai-token"
        viewModel.selectedRisks = [.critical]
        viewModel.selectedRecommendations = [.delete]
        viewModel.selectedAssessmentStatuses = [.fresh]
        await viewModel.updateSearchResultsImmediatelyForTesting()
        #expect(viewModel.visibleItems.map(\.id) == [items[0].id])
        viewModel.resetFilters()
        viewModel.sortMode = .actionability
        await viewModel.updateSearchResultsImmediatelyForTesting()
        #expect(viewModel.visibleItems.first?.id == items[0].id)
        #expect((await index.upsertBatches).map(\.count) == [1, 1])
    }

    @Test("仅搜索筛选排序不调用 AI、不 upsert、不 full rebuild")
    func searchOnlyOperationsDoNotMutateDocumentsOrAI() async {
        let items = makeItems(count: 3)
        let ai = RecordingAIService()
        let index = RecordingAIUpsertSearchIndex()
        let viewModel = makeViewModel(items: items, aiService: ai, index: index)
        await finishInitialBuild(viewModel, index: index)
        let baselineMetrics = await index.metrics
        let baselinePipeline = viewModel.searchPipelineMetricsForTesting
        viewModel.toggleItem(items[2])
        let selection = viewModel.selectedItemIDs

        viewModel.searchText = "cache"
        viewModel.selectedModules = [.developerCaches]
        viewModel.selectedAssessmentStatuses = [.notAnalyzed]
        viewModel.sortMode = .size
        await viewModel.updateSearchResultsImmediatelyForTesting()
        viewModel.resetFilters()
        await viewModel.waitForSearchToSettleForTesting()

        let metrics = await index.metrics
        #expect(metrics.fullBuildCount == baselineMetrics.fullBuildCount)
        #expect(metrics.batchUpsertCount == baselineMetrics.batchUpsertCount)
        #expect(metrics.documentNormalizationCount == baselineMetrics.documentNormalizationCount)
        #expect(viewModel.searchPipelineMetricsForTesting == baselinePipeline)
        #expect(await ai.stateLookupCount == 0)
        #expect(await ai.analysisCallCount == 0)
        #expect(viewModel.selectedItemIDs == selection)
    }

    @Test("initial build 失败时 AI 同步复用 detached full-build recovery")
    func failedInitialBuildUsesFullBuildRecoveryInsteadOfUpsert() async throws {
        let items = makeItems(count: 2)
        let assessment = try AIAssessment.fixture(summary: "recovery-ai-token")
        let subject = try AIAssessmentSubjectFactory().cleanupSubject(for: items[0])
        let ai = RecordingAIService(states: [subject.subjectID: .cached(assessment)])
        let index = RecordingAIUpsertSearchIndex()
        let builder = FailingOnceAIUpsertDocumentBuilder()
        let viewModel = makeViewModel(
            items: items,
            aiService: ai,
            index: index,
            builder: builder
        )
        await viewModel.waitForSearchIndexBuildForTesting()
        #expect(!viewModel.isSearchIndexReady)

        await viewModel.loadCachedAssessments()

        #expect(viewModel.isSearchIndexReady)
        #expect(await builder.callCount == 2)
        #expect(viewModel.searchPipelineMetricsForTesting.documentBuildCount == 2)
        #expect((await index.metrics).fullBuildCount == 1)
        #expect((await index.metrics).batchUpsertCount == 0)
        viewModel.searchText = "recovery-ai-token"
        await viewModel.updateSearchResultsImmediatelyForTesting()
        #expect(viewModel.visibleItems.map(\.id) == [items[0].id])
    }

    private func finishInitialBuild(
        _ viewModel: ResultsViewModel,
        index: RecordingAIUpsertSearchIndex
    ) async {
        await viewModel.waitForSearchIndexBuildForTesting()
        await viewModel.waitForSearchToSettleForTesting()
        await index.resetRecordings()
    }

    private func makeViewModel(
        items: [CleanableItem],
        aiService: any AIAnalysisServing,
        index: RecordingAIUpsertSearchIndex,
        builder: any ResultSearchDocumentBuilding = DefaultResultSearchDocumentBuilder()
    ) -> ResultsViewModel {
        ResultsViewModel(
            results: [ScanResult(module: .developerCaches, items: items)],
            aiService: aiService,
            searchIndex: index,
            searchDebouncer: ImmediateAIUpsertSearchDebouncer(),
            searchDocumentBuilder: builder
        )
    }

    private func makeItems(count: Int) -> [CleanableItem] {
        (0..<count).map { index in
            CleanableItem.appFixture(
                path: "/tmp/ai-upsert-\(index)",
                displayName: "AI Upsert \(index)",
                size: Int64(1_024 + index),
                fileIdentity: FileIdentity(
                    device: 71,
                    inode: UInt64(8_000 + index),
                    kind: .directory
                )
            )
        }
    }
}
