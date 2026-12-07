import Foundation
import Testing
import MacCleanerCore
@testable import DevClean

private actor ControlledSearchDebouncer: ResultSearchDebouncing {
    private var callCount = 0
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func wait() async throws {
        callCount += 1
        resumeWaiters()
        await withCheckedContinuation { continuations.append($0) }
    }

    func waitUntilCallCount(_ expected: Int) async {
        guard callCount < expected else { return }
        await withCheckedContinuation { waiters.append((expected, $0)) }
    }

    func releaseAll() {
        let pending = continuations
        continuations.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }

    private func resumeWaiters() {
        var pending: [(Int, CheckedContinuation<Void, Never>)] = []
        for waiter in waiters {
            if callCount >= waiter.0 {
                waiter.1.resume()
            } else {
                pending.append(waiter)
            }
        }
        waiters = pending
    }
}

private struct ImmediateSearchDebouncer: ResultSearchDebouncing {
    func wait() async throws {}
}

private actor ControlledResultSearchIndexService: ResultSearchIndexServing {
    private let backing = ResultSearchIndex()
    private let defaultIDs: [String]
    private let responsesByText: [String: [String]]
    private let blockedTexts: Set<String>
    private var observedQueriesStorage: [ResultSearchQuery] = []
    private var startedCounts: [String: Int] = [:]
    private var finishedCounts: [String: Int] = [:]
    private var startedWaiters: [(String, Int, CheckedContinuation<Void, Never>)] = []
    private var finishedWaiters: [(String, Int, CheckedContinuation<Void, Never>)] = []
    private var queryContinuations: [String: [CheckedContinuation<Void, Never>]] = [:]

    init(
        defaultIDs: [String],
        responsesByText: [String: [String]] = [:],
        blockedTexts: Set<String> = []
    ) {
        self.defaultIDs = defaultIDs
        self.responsesByText = responsesByText
        self.blockedTexts = blockedTexts
    }

    func beginFullBuild(generation: UInt64) async {
        await backing.beginFullBuild(generation: generation)
    }

    func replaceAll(_ documents: [SearchDocument], generation: UInt64) async -> Bool {
        await backing.replaceAll(documents, generation: generation)
    }

    func beginIncrementalUpdate(
        ids: [String]
    ) async -> [String: ResultSearchIndex.IncrementalToken] {
        await backing.beginIncrementalUpdate(ids: ids)
    }

    func upsertIfCurrent(
        _ updates: [ResultSearchIndex.IncrementalUpdate]
    ) async -> ResultSearchIndex.IncrementalUpsertResult {
        await backing.upsertIfCurrent(updates)
    }

    func searchIDs(_ query: ResultSearchQuery) async -> [String] {
        observedQueriesStorage.append(query)
        startedCounts[query.text, default: 0] += 1
        resumeStartedWaiters()
        if blockedTexts.contains(query.text) {
            await withCheckedContinuation {
                queryContinuations[query.text, default: []].append($0)
            }
        }
        let result = responsesByText[query.text] ?? defaultIDs
        finishedCounts[query.text, default: 0] += 1
        resumeFinishedWaiters()
        return result
    }

    var metrics: ResultSearchIndex.Metrics {
        get async { await backing.metrics }
    }

    var observedQueries: [ResultSearchQuery] {
        observedQueriesStorage
    }

    func resetObservedQueries() {
        observedQueriesStorage.removeAll()
        startedCounts.removeAll()
        finishedCounts.removeAll()
    }

    func waitUntilQueryStarted(text: String, count: Int = 1) async {
        guard startedCounts[text, default: 0] < count else { return }
        await withCheckedContinuation { startedWaiters.append((text, count, $0)) }
    }

    func waitUntilQueryFinished(text: String, count: Int = 1) async {
        guard finishedCounts[text, default: 0] < count else { return }
        await withCheckedContinuation { finishedWaiters.append((text, count, $0)) }
    }

    func releaseQueries(text: String) {
        let pending = queryContinuations.removeValue(forKey: text) ?? []
        for continuation in pending {
            continuation.resume()
        }
    }

    private func resumeStartedWaiters() {
        var pending: [(String, Int, CheckedContinuation<Void, Never>)] = []
        for waiter in startedWaiters {
            if startedCounts[waiter.0, default: 0] >= waiter.1 {
                waiter.2.resume()
            } else {
                pending.append(waiter)
            }
        }
        startedWaiters = pending
    }

    private func resumeFinishedWaiters() {
        var pending: [(String, Int, CheckedContinuation<Void, Never>)] = []
        for waiter in finishedWaiters {
            if finishedCounts[waiter.0, default: 0] >= waiter.1 {
                waiter.2.resume()
            } else {
                pending.append(waiter)
            }
        }
        finishedWaiters = pending
    }
}

private actor BlockingInitialSearchDocumentBuilder: ResultSearchDocumentBuilding {
    private var started = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private(set) var observedCancellation = false
    private let factory = SearchDocumentFactory()

    func makeDocuments(
        items: [CleanableItem],
        assessmentStates: [UUID: AIAssessmentState]
    ) async throws -> [SearchDocument] {
        started = true
        for waiter in startedWaiters {
            waiter.resume()
        }
        startedWaiters.removeAll()
        await withCheckedContinuation { releaseContinuation = $0 }
        observedCancellation = Task.isCancelled
        try Task.checkCancellation()
        return items.map {
            factory.makeDocument(item: $0, assessmentState: assessmentStates[$0.id])
        }
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { startedWaiters.append($0) }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

@MainActor
@Suite("Results search generation")
struct ResultsSearchGenerationTests {
    @Test("旧慢查询在新查询提交后返回也不能覆盖最新可见项")
    func staleSlowQueryCannotOverwriteLatestQuery() async {
        let items = makeItems()
        let service = ControlledResultSearchIndexService(
            defaultIDs: items.map { $0.id.uuidString },
            responsesByText: [
                "old": [items[0].id.uuidString],
                "new": [items[1].id.uuidString],
            ],
            blockedTexts: ["old"]
        )
        let debounce = ControlledSearchDebouncer()
        let viewModel = makeViewModel(items: items, service: service, debouncer: debounce)
        await finishInitialBuild(viewModel, service: service)

        viewModel.searchText = "old"
        await debounce.waitUntilCallCount(1)
        await debounce.releaseAll()
        await service.waitUntilQueryStarted(text: "old")

        viewModel.searchText = "new"
        await debounce.waitUntilCallCount(2)
        await debounce.releaseAll()
        await service.waitUntilQueryFinished(text: "new")
        await service.releaseQueries(text: "old")
        await viewModel.waitForSearchToSettleForTesting()

        #expect(viewModel.visibleItems.map(\.id) == [items[1].id])
    }

    @Test("受控 debounce 下连续输入只查询最终文本")
    func rapidChangesExecuteOnlyFinalQuery() async {
        let items = makeItems()
        let service = ControlledResultSearchIndexService(
            defaultIDs: items.map { $0.id.uuidString }
        )
        let debounce = ControlledSearchDebouncer()
        let viewModel = makeViewModel(items: items, service: service, debouncer: debounce)
        await finishInitialBuild(viewModel, service: service)

        viewModel.searchText = "c"
        await debounce.waitUntilCallCount(1)
        viewModel.searchText = "ca"
        await debounce.waitUntilCallCount(2)
        viewModel.searchText = "cache-final"
        await debounce.waitUntilCallCount(3)

        #expect(await service.observedQueries.isEmpty)
        await debounce.releaseAll()
        await viewModel.waitForSearchToSettleForTesting()

        let queries = await service.observedQueries
        #expect(queries.count == 1)
        #expect(queries.first?.text == "cache-final")
    }

    @Test("调度 generation 捕获文本、全部筛选、最小尺寸和排序值")
    func scheduledQueryCapturesEveryValue() async throws {
        let items = makeItems()
        let service = ControlledResultSearchIndexService(
            defaultIDs: items.map { $0.id.uuidString }
        )
        let debounce = ControlledSearchDebouncer()
        let viewModel = makeViewModel(items: items, service: service, debouncer: debounce)
        await finishInitialBuild(viewModel, service: service)

        viewModel.searchText = "captured"
        await debounce.waitUntilCallCount(1)
        viewModel.selectedModules = [.xcode, .developerCaches]
        await debounce.waitUntilCallCount(2)
        viewModel.selectedRisks = [.high, .critical]
        await debounce.waitUntilCallCount(3)
        viewModel.selectedRecommendations = [.inspect, .keep]
        await debounce.waitUntilCallCount(4)
        viewModel.selectedAssessmentStatuses = [.cached, .failed]
        await debounce.waitUntilCallCount(5)
        viewModel.minimumAllocatedSize = 4_096
        await debounce.waitUntilCallCount(6)
        viewModel.sortMode = .size
        await debounce.waitUntilCallCount(7)

        await debounce.releaseAll()
        await viewModel.waitForSearchToSettleForTesting()

        let query = try #require(await service.observedQueries.only)
        #expect(query.text == "captured")
        #expect(query.modules == [.xcode, .developerCaches])
        #expect(query.risks == [.high, .critical])
        #expect(query.recommendations == [.inspect, .keep])
        #expect(query.assessmentStatuses == [.cached, .failed])
        #expect(query.minimumAllocatedSize == 4_096)
        #expect(query.sortMode == .size)
    }

    @Test("reset 只推进一次 generation 和一次查询且旧查询不能回来")
    func resetSchedulesExactlyOneLatestQuery() async {
        let items = makeItems()
        let service = ControlledResultSearchIndexService(
            defaultIDs: items.map { $0.id.uuidString },
            responsesByText: [
                "reset-old": [items[0].id.uuidString],
                "": [items[1].id.uuidString],
            ],
            blockedTexts: ["reset-old"]
        )
        let debounce = ControlledSearchDebouncer()
        let viewModel = makeViewModel(items: items, service: service, debouncer: debounce)
        await finishInitialBuild(viewModel, service: service)
        viewModel.toggleItem(items[2])
        let selection = viewModel.selectedItemIDs

        viewModel.selectedModules = [.xcode]
        await debounce.waitUntilCallCount(1)
        viewModel.selectedRisks = [.high]
        await debounce.waitUntilCallCount(2)
        viewModel.selectedRecommendations = [.inspect]
        await debounce.waitUntilCallCount(3)
        viewModel.selectedAssessmentStatuses = [.failed]
        await debounce.waitUntilCallCount(4)
        viewModel.minimumAllocatedSize = 2_048
        await debounce.waitUntilCallCount(5)
        viewModel.sortMode = .actionability
        await debounce.waitUntilCallCount(6)
        viewModel.searchText = "reset-old"
        await debounce.waitUntilCallCount(7)
        await debounce.releaseAll()
        await service.waitUntilQueryStarted(text: "reset-old")

        let generationBeforeReset = viewModel.searchGenerationForTesting
        viewModel.resetFilters()
        #expect(viewModel.searchGenerationForTesting == generationBeforeReset + 1)
        await debounce.waitUntilCallCount(8)
        await debounce.releaseAll()
        await service.waitUntilQueryFinished(text: "")
        await service.releaseQueries(text: "reset-old")
        await viewModel.waitForSearchToSettleForTesting()

        let queries = await service.observedQueries
        #expect(queries.map(\.text) == ["reset-old", ""])
        #expect(viewModel.searchText.isEmpty)
        #expect(viewModel.selectedModules.isEmpty)
        #expect(viewModel.selectedRisks.isEmpty)
        #expect(viewModel.selectedRecommendations.isEmpty)
        #expect(viewModel.selectedAssessmentStatuses.isEmpty)
        #expect(viewModel.minimumAllocatedSize == nil)
        #expect(viewModel.sortMode == .relevance)
        #expect(viewModel.visibleItems.map(\.id) == [items[1].id])
        #expect(viewModel.selectedItemIDs == selection)
    }

    @Test("搜索筛选排序与 reset 不重建文档、不调用 AI、不改变选择")
    func queryChangesDoNotRebuildOrMutateOtherState() async {
        let items = makeItems()
        let service = ControlledResultSearchIndexService(
            defaultIDs: items.map { $0.id.uuidString }
        )
        let ai = RecordingAIService()
        let viewModel = makeViewModel(
            items: items,
            service: service,
            debouncer: ImmediateSearchDebouncer(),
            aiService: ai
        )
        await finishInitialBuild(viewModel, service: service)
        let indexBefore = await service.metrics
        let pipelineBefore = viewModel.searchPipelineMetricsForTesting
        viewModel.toggleItem(items[0])
        let selection = viewModel.selectedItemIDs

        viewModel.searchText = "cache"
        viewModel.selectedModules = [.developerCaches]
        viewModel.sortMode = .size
        await viewModel.updateSearchResultsImmediatelyForTesting()
        viewModel.resetFilters()
        await viewModel.waitForSearchToSettleForTesting()

        let indexAfter = await service.metrics
        let pipelineAfter = viewModel.searchPipelineMetricsForTesting
        #expect(indexAfter.fullBuildCount == indexBefore.fullBuildCount)
        #expect(indexAfter.batchUpsertCount == indexBefore.batchUpsertCount)
        #expect(indexAfter.documentNormalizationCount == indexBefore.documentNormalizationCount)
        #expect(pipelineAfter == pipelineBefore)
        #expect(await ai.analysisCallCount == 0)
        #expect(viewModel.selectedItemIDs == selection)
    }

    @Test("ID 映射保留 actor 顺序并忽略未知 ID")
    func idMappingPreservesOrderAndIgnoresUnknownIDs() async {
        let items = makeItems()
        let service = ControlledResultSearchIndexService(
            defaultIDs: items.map { $0.id.uuidString },
            responsesByText: [
                "ordered": [items[2].id.uuidString, "unknown-id", items[0].id.uuidString],
            ]
        )
        let viewModel = makeViewModel(
            items: items,
            service: service,
            debouncer: ImmediateSearchDebouncer()
        )
        await finishInitialBuild(viewModel, service: service)

        viewModel.searchText = "ordered"
        await viewModel.updateSearchResultsImmediatelyForTesting()

        #expect(viewModel.visibleItems.map(\.id) == [items[2].id, items[0].id])
    }

    @Test("替换等待 readiness 的查询不取消共享 build 且完成后自动执行最新查询")
    func replacingPreReadyQueryDoesNotCancelSharedBuild() async {
        let items = makeItems()
        let service = ControlledResultSearchIndexService(
            defaultIDs: items.map { $0.id.uuidString },
            responsesByText: ["latest-before-ready": [items[1].id.uuidString]]
        )
        let debounce = ControlledSearchDebouncer()
        let builder = BlockingInitialSearchDocumentBuilder()
        let viewModel = makeViewModel(
            items: items,
            service: service,
            debouncer: debounce,
            builder: builder
        )
        await builder.waitUntilStarted()

        viewModel.searchText = "old-before-ready"
        await debounce.waitUntilCallCount(1)
        await debounce.releaseAll()
        viewModel.searchText = "latest-before-ready"
        await debounce.waitUntilCallCount(2)
        await debounce.releaseAll()

        await builder.release()
        await viewModel.waitForSearchIndexBuildForTesting()
        await viewModel.waitForSearchToSettleForTesting()

        let metrics = await service.metrics
        let queries = await service.observedQueries
        #expect(!(await builder.observedCancellation))
        #expect(viewModel.isSearchIndexReady)
        #expect(viewModel.visibleItems.map(\.id) == [items[1].id])
        #expect(queries.map(\.text) == ["latest-before-ready"])
        #expect(metrics.fullBuildCount == 1)
        #expect(viewModel.searchPipelineMetricsForTesting.documentBuildCount == 1)
    }

    private func finishInitialBuild(
        _ viewModel: ResultsViewModel,
        service: ControlledResultSearchIndexService
    ) async {
        await viewModel.waitForSearchIndexBuildForTesting()
        await viewModel.waitForSearchToSettleForTesting()
        await service.resetObservedQueries()
    }

    private func makeViewModel(
        items: [CleanableItem],
        service: any ResultSearchIndexServing,
        debouncer: any ResultSearchDebouncing,
        aiService: any AIAnalysisServing = RecordingAIService(),
        builder: any ResultSearchDocumentBuilding = DefaultResultSearchDocumentBuilder()
    ) -> ResultsViewModel {
        ResultsViewModel(
            results: [ScanResult(module: .developerCaches, items: items)],
            aiService: aiService,
            searchIndex: service,
            searchDebouncer: debouncer,
            searchDocumentBuilder: builder
        )
    }

    private func makeItems() -> [CleanableItem] {
        [
            CleanableItem.appFixture(
                path: "/tmp/generation-a",
                displayName: "Generation A",
                fileIdentity: FileIdentity(device: 1, inode: 101, kind: .directory)
            ),
            CleanableItem.appFixture(
                path: "/tmp/generation-b",
                displayName: "Generation B",
                category: .xcode,
                fileIdentity: FileIdentity(device: 1, inode: 102, kind: .directory)
            ),
            CleanableItem.appFixture(
                path: "/tmp/generation-c",
                displayName: "Generation C",
                category: .applicationCaches,
                fileIdentity: FileIdentity(device: 1, inode: 103, kind: .directory)
            ),
        ]
    }
}

private extension Array {
    var only: Element? {
        count == 1 ? first : nil
    }
}
