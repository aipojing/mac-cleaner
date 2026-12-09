import Foundation
import MacCleanerCore

protocol ResultSearchDocumentBuilding: Sendable {
    func makeDocuments(
        items: [CleanableItem],
        assessmentStates: [UUID: AIAssessmentState]
    ) async throws -> [SearchDocument]
}

struct DefaultResultSearchDocumentBuilder: ResultSearchDocumentBuilding {
    private let factory: SearchDocumentFactory

    init(factory: SearchDocumentFactory = SearchDocumentFactory()) {
        self.factory = factory
    }

    func makeDocuments(
        items: [CleanableItem],
        assessmentStates: [UUID: AIAssessmentState]
    ) async throws -> [SearchDocument] {
        var documents: [SearchDocument] = []
        documents.reserveCapacity(items.count)
        for (offset, item) in items.enumerated() {
            if offset.isMultiple(of: 256) {
                try Task.checkCancellation()
            }
            documents.append(factory.makeDocument(
                item: item,
                assessmentState: assessmentStates[item.id]
            ))
        }
        try Task.checkCancellation()
        return documents
    }
}

struct ResultsSearchPipelineMetrics: Equatable {
    let documentBuildCount: Int
    let itemLookupBuildCount: Int
}

protocol ResultSearchIndexServing: Sendable {
    func beginFullBuild(generation: UInt64) async
    func replaceAll(_ documents: [SearchDocument], generation: UInt64) async -> Bool
    func beginIncrementalUpdate(
        ids: [String]
    ) async -> [String: ResultSearchIndex.IncrementalToken]
    func upsertIfCurrent(
        _ updates: [ResultSearchIndex.IncrementalUpdate]
    ) async -> ResultSearchIndex.IncrementalUpsertResult
    func searchIDs(_ query: ResultSearchQuery) async -> [String]
    var metrics: ResultSearchIndex.Metrics { get async }
}

extension ResultSearchIndex: ResultSearchIndexServing {}

protocol ResultSearchDebouncing: Sendable {
    func wait() async throws
}

struct ProductionResultSearchDebouncer: ResultSearchDebouncing {
    func wait() async throws {
        try await Task.sleep(for: .milliseconds(150))
    }
}

@Observable
@MainActor
final class ResultsViewModel {
    static let analysisBatchSize = 10

    var results: [ScanResult]
    var selectedItemIDs: Set<UUID> {
        didSet { refreshSelectionDerived() }
    }
    var selectedModuleID: ModuleIdentifier?
    private var itemTotals: ResultsItemTotals
    private var selectionDerived: ResultsSelectionDerived

    // MARK: - 搜索与筛选（纯本地：不调用 AI，不改变选择状态）

    var searchText: String = "" {
        didSet { scheduleSearchUpdate() }
    }
    var selectedModules: Set<ModuleIdentifier> = [] {
        didSet { scheduleSearchUpdate() }
    }
    var selectedRisks: Set<AIRiskLevel> = [] {
        didSet { scheduleSearchUpdate() }
    }
    var selectedRecommendations: Set<AIRecommendation> = [] {
        didSet { scheduleSearchUpdate() }
    }
    var selectedAssessmentStatuses: Set<AssessmentStatus> = [] {
        didSet { scheduleSearchUpdate() }
    }
    var minimumAllocatedSize: Int64? = nil {
        didSet { scheduleSearchUpdate() }
    }
    var sortMode: ResultSortMode = .relevance {
        didSet { scheduleSearchUpdate() }
    }
    /// 搜索 + 筛选 + 排序后的可见条目。搜索未激活时等于全部条目。
    private(set) var visibleItems: [CleanableItem] = []
    private var searchTask: Task<Void, Never>?
    private var searchGeneration: UInt64 = 0
    private var isSuppressingSearchScheduling = false
    private var inFlightSearchTaskCount = 0
    private var searchSettleWaiters: [CheckedContinuation<Void, Never>] = []
    private var allItemsStorage: [CleanableItem]
    private var itemBySearchID: [String: CleanableItem]
    private let searchIndex: any ResultSearchIndexServing
    private let searchDebouncer: any ResultSearchDebouncing
    private let searchDocumentBuilder: any ResultSearchDocumentBuilding
    private var searchIndexBuildTask: Task<Void, Never>?
    private var searchIndexBuildGeneration: UInt64 = 0
    private var searchDocumentBuildCount = 0
    private let itemLookupBuildCount: Int
    private(set) var isSearchIndexReady = false

    /// 分组列表（未搜索时）中某个模块的条目顺序，跟随所选排序方式；相同键保持扫描顺序。
    func orderedItems(for result: ScanResult) -> [CleanableItem] {
        switch sortMode {
        case .relevance:
            return result.items
        case .size:
            return stableSorted(result.items) { $0.allocatedSize > $1.allocatedSize }
        case .actionability:
            return stableSorted(result.items) { actionabilityKey($0) > actionabilityKey($1) }
        }
    }

    private func actionabilityKey(_ item: CleanableItem) -> Int {
        let assessment = assessmentStates[item.id]?.assessment
        return ResultSearchEngine.recommendationRank(assessment?.recommendation) * 10
            + ResultSearchEngine.riskRank(assessment?.risk)
    }

    private func stableSorted(
        _ items: [CleanableItem],
        by areInIncreasingOrder: (CleanableItem, CleanableItem) -> Bool
    ) -> [CleanableItem] {
        items.enumerated().sorted { lhs, rhs in
            if areInIncreasingOrder(lhs.element, rhs.element) { return true }
            if areInIncreasingOrder(rhs.element, lhs.element) { return false }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// 搜索或任意筛选处于激活状态。
    var isSearchActive: Bool {
        !searchText.trimmingCharacters(in: .whitespaces).isEmpty
            || !selectedModules.isEmpty
            || !selectedRisks.isEmpty
            || !selectedRecommendations.isEmpty
            || !selectedAssessmentStatuses.isEmpty
            || minimumAllocatedSize != nil
    }

    // MARK: - AI 状态（独立于选择状态，永不修改 selectedItemIDs）

    /// 按条目索引的 AI 判断状态。缓存命中自动展示但不联网；
    /// 缓存缺失显示“未分析”，只有用户显式点击才请求。
    var assessmentStates: [UUID: AIAssessmentState] = [:]
    var isBatchAnalyzing = false
    private(set) var batchAnalyzingItemIDs: Set<UUID> = []

    private let aiService: any AIAnalysisServing
    private let subjectFactory: AIAssessmentSubjectFactory
    private var analysisGeneration: UInt64 = 0
    /// 大文件模块的受保护子树（~/.colima 等）：条目可展示，不可勾选。
    private let largeFileProtectedZones: [LargeFileProtectedZone]

    init(
        results: [ScanResult],
        aiService: any AIAnalysisServing,
        subjectFactory: AIAssessmentSubjectFactory = AIAssessmentSubjectFactory(),
        searchIndex: any ResultSearchIndexServing = ResultSearchIndex(),
        searchDebouncer: any ResultSearchDebouncing = ProductionResultSearchDebouncer(),
        searchDocumentBuilder: any ResultSearchDocumentBuilding = DefaultResultSearchDocumentBuilder(),
        largeFileProtectedZones: [LargeFileProtectedZone] = LargeFileProtection.zones(home: DiskScanner.homeDirectory),
        lastSelection: LastCleanupSelectionStore? = nil
    ) {
        let items = results.flatMap(\.items)
        self.results = results
        self.aiService = aiService
        self.largeFileProtectedZones = largeFileProtectedZones
        self.subjectFactory = subjectFactory
        self.allItemsStorage = items
        self.itemBySearchID = Dictionary(items.map { ($0.id.uuidString, $0) }) { first, _ in first }
        self.searchIndex = searchIndex
        self.searchDebouncer = searchDebouncer
        self.searchDocumentBuilder = searchDocumentBuilder
        self.itemLookupBuildCount = 1
        // 产品原则：所有扫描结果默认不选中，只有用户主动操作才改变选择状态。
        // selectedItemIDs 的 didSet 会读 self，所以放在其余存储属性之后。
        let initialIDs = CleanupSelectionPolicy.initialSelection(from: items)
        let totals = ResultsItemTotals(results: results, items: items)
        self.itemTotals = totals
        self.selectionDerived = ResultsSelectionDerived(
            items: items,
            selectedIDs: initialIDs,
            hasMultiLink: totals.hasMultiLink
        )
        self.selectedModuleID = results.first?.module
        self.visibleItems = items
        self.restoredSelectionCount = 0
        self.selectedItemIDs = initialIDs
        startSearchIndexBuild()
        restoreLastSelection(lastSelection?.load())
    }

    var allItems: [CleanableItem] {
        allItemsStorage
    }

    /// 清理结束后留在结果页：去掉已成功清理的路径，失败项继续保持勾选。
    /// 一条都没成功时不改结果，也不改选择。
    func applyCleanupReports(_ reports: [CleanupReport]) {
        let removedPaths = Set(
            reports.filter { !$0.dryRun }.flatMap { $0.deletedItems.map(\.path) }
        )
        guard !removedPaths.isEmpty else { return }

        let failedPaths = Set(reports.flatMap { $0.failedItems.map(\.path) })
        results = results.compactMap { result in
            let items = result.items.filter { !removedPaths.contains($0.path) }
            guard !items.isEmpty || !result.issues.isEmpty else { return nil }
            return ScanResult(
                module: result.module,
                items: items,
                scanDuration: result.scanDuration,
                issues: result.issues
            )
        }
        replaceStoredItems(results.flatMap(\.items), selectingPaths: failedPaths)
    }

    func replaceStoredItems(
        _ items: [CleanableItem],
        selectingPaths: Set<String>
    ) {
        allItemsStorage = items
        itemBySearchID = Dictionary(
            items.map { ($0.id.uuidString, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var ids = selectedItemIDs.intersection(items.map(\.id))
        for item in items where selectingPaths.contains(item.path) {
            ids.insert(item.id)
        }
        selectedItemIDs = ids
        refreshItemTotals()
        if selectedModuleID == nil || !results.contains(where: { $0.module == selectedModuleID }) {
            selectedModuleID = results.first?.module
        }
        let remainingIDs = Set(items.map(\.id))
        visibleItems = isSearchActive
            ? visibleItems.filter { remainingIDs.contains($0.id) }
            : items
        startSearchIndexBuild()
    }

    var selectedItems: [CleanableItem] {
        allItems.filter { selectedItemIDs.contains($0.id) }
    }

    /// 选中项预计可释放的物理空间。选择变化时已经算好。
    var totalSelectedSize: Int64 {
        selectionDerived.totalSelectedSize
    }

    /// 分组标题使用的已选空间。跨模块共享同一 inode 时，物理空间只归属
    /// 一个固定优先级模块，因此所有模块小计之和始终等于 totalSelectedSize。
    func selectedSize(for moduleID: ModuleIdentifier) -> Int64 {
        selectionDerived.selectedSizeByModule[moduleID, default: 0]
    }

    var selectedCount: Int {
        selectedItemIDs.count
    }

    /// 为真时列表只显示当前已勾选的条目。
    var showsSelectedOnly = false
    /// 本次结果页按上次清理自动勾上的数量。清空选择后归零。
    var restoredSelectionCount = 0

    /// 全部候选的物理占用。结果列表变化时算一次。
    var totalSize: Int64 {
        itemTotals.totalSize
    }

    /// 单个模块的候选体积。结果列表变化时算一次。
    func moduleTotalSize(for moduleID: ModuleIdentifier) -> Int64 {
        itemTotals.moduleSizes[moduleID, default: 0]
    }

    private func refreshItemTotals() {
        itemTotals = ResultsItemTotals(results: results, items: allItemsStorage)
    }

    private func refreshSelectionDerived() {
        selectionDerived = ResultsSelectionDerived(
            items: allItemsStorage,
            selectedIDs: selectedItemIDs,
            hasMultiLink: itemTotals.hasMultiLink
        )
    }

    var itemsForCurrentModule: [CleanableItem] {
        guard let moduleID = selectedModuleID else { return [] }
        return allItemsStorage.filter { $0.category == moduleID }
    }

    // MARK: - AI 加载与显式分析

    /// 未分析且可请求批量分析的条目数（缓存缺失 + 无旧结果的失败项）。
    var unanalyzedCount: Int {
        allItems.filter { item in
            switch assessmentStates[item.id] {
            case .notAnalyzed:
                return true
            case let .failed(_, previous):
                return previous == nil
            default:
                return false
            }
        }.count
    }

    /// 顶部批量动作本次实际提交的数量。限制为单个 DeepSeek 请求的
    /// 最大条目数，避免把整页候选一次性切成无反馈的加载状态。
    var nextAnalysisBatchCount: Int {
        min(unanalyzedCount, Self.analysisBatchSize)
    }

    func isPartOfBatchAnalysis(_ item: CleanableItem) -> Bool {
        batchAnalyzingItemIDs.contains(item.id)
    }

    /// 结果页出现后调用：只读本地缓存，绝不触发网络请求。
    func loadCachedAssessments() async {
        let pairs = await ResultsAssessmentWork.subjects(
            for: allItemsStorage,
            factory: subjectFactory
        )
        let states = await aiService.states(for: pairs.map(\.subject))
        for (item, subject) in pairs {
            if let state = states[subject.subjectID] {
                assessmentStates[item.id] = state
            } else {
                assessmentStates[item.id] = .notAnalyzed
            }
        }
        await synchronizeSearchDocuments(for: pairs.map(\.item))
    }

    /// 用户点击单项“AI 分析”。缓存命中项不重复请求。
    func analyzeItem(_ item: CleanableItem) async {
        let pairs = await ResultsAssessmentWork.subjects(for: [item], factory: subjectFactory)
        guard let subject = pairs.first?.subject else { return }
        let generationAtStart = analysisGeneration
        assessmentStates[item.id] = .loading(previous: assessmentStates[item.id]?.assessment)
        await synchronizeSearchDocument(for: item, analysisGeneration: generationAtStart)
        guard generationAtStart == analysisGeneration else { return }
        let states = await aiService.analyze(
            [subject],
            forceRefresh: false,
            caller: AIAnalysisCaller.results
        )
        guard generationAtStart == analysisGeneration else { return }
        if let state = states[subject.subjectID] {
            assessmentStates[item.id] = state
            // The post-service generation check is the commit point. Once the
            // terminal UI state is written, finish its matching index/query
            // publication even if a later cancel arrives during that sync.
            await synchronizeSearchDocument(for: item)
        }
    }

    /// 用户点击“AI 重新检查”：强制联网，失败保留旧结果。
    func reanalyzeItem(_ item: CleanableItem) async {
        let pairs = await ResultsAssessmentWork.subjects(for: [item], factory: subjectFactory)
        guard let subject = pairs.first?.subject else { return }
        let generationAtStart = analysisGeneration
        assessmentStates[item.id] = .loading(previous: assessmentStates[item.id]?.assessment)
        await synchronizeSearchDocument(for: item, analysisGeneration: generationAtStart)
        guard generationAtStart == analysisGeneration else { return }
        let states = await aiService.analyze(
            [subject],
            forceRefresh: true,
            caller: AIAnalysisCaller.results
        )
        guard generationAtStart == analysisGeneration else { return }
        if let state = states[subject.subjectID] {
            assessmentStates[item.id] = state
            await synchronizeSearchDocument(for: item)
        }
    }

    /// 用户点击批量按钮：每次最多分析下一批 10 个未判断项，
    /// 已有缓存不重查，批次外条目仍可单独分析。不改变任何选择状态。
    func analyzeMissingItems() async {
        guard !isBatchAnalyzing else { return }
        let targets = Array(allItems.filter { item in
            switch assessmentStates[item.id] {
            case .notAnalyzed:
                return true
            case let .failed(_, previous):
                return previous == nil
            default:
                return false
            }
        }.prefix(Self.analysisBatchSize))
        let pairs = await ResultsAssessmentWork.subjects(for: targets, factory: subjectFactory)
        guard !pairs.isEmpty else { return }

        let generationAtStart = analysisGeneration
        isBatchAnalyzing = true
        batchAnalyzingItemIDs = Set(pairs.map(\.item.id))
        for (item, _) in pairs {
            assessmentStates[item.id] = .loading(previous: assessmentStates[item.id]?.assessment)
        }
        await synchronizeSearchDocuments(
            for: pairs.map(\.item),
            analysisGeneration: generationAtStart
        )
        guard generationAtStart == analysisGeneration else { return }

        let states = await aiService.analyze(
            pairs.map(\.subject),
            forceRefresh: false,
            caller: AIAnalysisCaller.results
        )
        guard generationAtStart == analysisGeneration else { return }
        for (item, subject) in pairs {
            if let state = states[subject.subjectID] {
                assessmentStates[item.id] = state
            } else {
                assessmentStates[item.id] = .notAnalyzed
            }
        }
        isBatchAnalyzing = false
        batchAnalyzingItemIDs.removeAll()
        await synchronizeSearchDocuments(for: pairs.map(\.item))
    }

    /// 用户取消批量分析：停止后续批次。
    func cancelAIAnalysis() async {
        analysisGeneration &+= 1
        let loadingIDs = Set(assessmentStates.compactMap { id, state in
            if case .loading = state { return id }
            return nil
        })
        isBatchAnalyzing = false
        batchAnalyzingItemIDs.removeAll()
        for (id, state) in assessmentStates {
            if case let .loading(previous) = state {
                assessmentStates[id] = previous.map { .cached($0) } ?? .notAnalyzed
            }
        }
        await aiService.cancelCurrentAnalysis(caller: AIAnalysisCaller.results)
        await synchronizeSearchDocuments(
            for: allItemsStorage.filter { loadingIDs.contains($0.id) }
        )
    }

    // MARK: - 本地可执行性（仅用于展示，执行时 guard 仍是最终裁决）

    /// 本地可执行性的唯一来源在 Core。AI 结论无权改变此结果。
    static func isLocallyExecutable(_ item: CleanableItem) -> Bool {
        CleanupSelectionPolicy.isExecutable(item)
    }

    // MARK: - 搜索引擎接入

    /// 测试入口：跳过 150ms debounce 立即重算可见条目。
    func updateSearchResultsImmediatelyForTesting() async {
        let task = scheduleSearchUpdate(debounced: false)
        await task?.value
    }

    /// 确定性等待当前与已被取代的 query task 都退出；不使用 timing sleep。
    func waitForSearchToSettleForTesting() async {
        while inFlightSearchTaskCount > 0 {
            await withCheckedContinuation { searchSettleWaiters.append($0) }
        }
    }

    /// Rebuilds the current assessment snapshot off MainActor. A current build
    /// failure restores the full cached list and leaves the index unready;
    /// a superseded build never writes UI state.
    func refreshSearchIndex() async {
        let task = startSearchIndexBuild()
        await task.value
    }

    func waitForSearchIndexBuildForTesting() async {
        await searchIndexBuildTask?.value
    }

    func searchIndexMetricsForTesting() async -> ResultSearchIndex.Metrics {
        await searchIndex.metrics
    }

    var searchGenerationForTesting: UInt64 {
        searchGeneration
    }

    var searchPipelineMetricsForTesting: ResultsSearchPipelineMetrics {
        ResultsSearchPipelineMetrics(
            documentBuildCount: searchDocumentBuildCount,
            itemLookupBuildCount: itemLookupBuildCount
        )
    }

    /// 重置全部搜索与筛选条件；只清筛选，绝不清选择状态。
    func resetFilters() {
        isSuppressingSearchScheduling = true
        searchText = ""
        selectedModules = []
        selectedRisks = []
        selectedRecommendations = []
        selectedAssessmentStatuses = []
        minimumAllocatedSize = nil
        sortMode = .relevance
        isSuppressingSearchScheduling = false
        scheduleSearchUpdate()
    }

    /// 捕获 value query 与 generation；用户输入走固定 150ms debounce，
    /// index-ready requery 与测试入口复用同一提交路径但跳过等待。
    @discardableResult
    private func scheduleSearchUpdate(debounced: Bool = true) -> Task<Void, Never>? {
        guard !isSuppressingSearchScheduling else { return nil }
        searchGeneration &+= 1
        let generation = searchGeneration
        let query = currentSearchQuery
        searchTask?.cancel()
        inFlightSearchTaskCount += 1
        let index = searchIndex
        let debouncer = searchDebouncer
        let task = Task { @MainActor [weak self] in
            defer { self?.searchTaskDidFinish() }
            if debounced {
                do {
                    try await debouncer.wait()
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            guard let self, await self.waitUntilSearchIndexReady() else { return }
            guard !Task.isCancelled else { return }
            let buildGeneration = self.searchIndexBuildGeneration
            let ids = await index.searchIDs(query)
            guard !Task.isCancelled,
                  generation == self.searchGeneration,
                  self.isSearchIndexReady,
                  buildGeneration == self.searchIndexBuildGeneration
            else { return }
            self.visibleItems = ids.compactMap { self.itemBySearchID[$0] }
        }
        searchTask = task
        return task
    }

    private var currentSearchQuery: ResultSearchQuery {
        ResultSearchQuery(
            text: searchText,
            modules: selectedModules,
            risks: selectedRisks,
            recommendations: selectedRecommendations,
            assessmentStatuses: selectedAssessmentStatuses,
            minimumAllocatedSize: minimumAllocatedSize,
            sortMode: sortMode
        )
    }

    private func waitUntilSearchIndexReady() async -> Bool {
        while !isSearchIndexReady {
            let generation = searchIndexBuildGeneration
            guard let task = searchIndexBuildTask else { return false }
            await task.value
            if isSearchIndexReady { return true }
            if generation == searchIndexBuildGeneration { return false }
        }
        return true
    }

    private func searchTaskDidFinish() {
        inFlightSearchTaskCount -= 1
        guard inFlightSearchTaskCount == 0 else { return }
        let waiters = searchSettleWaiters
        searchSettleWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private enum IncrementalSearchPreparation {
        case ready
        case rebuilt
        case unavailable
    }

    /// Waits for the shared build without owning or canceling it. If the
    /// current build failed, retry the existing detached full-build path with
    /// the latest assessment snapshot instead of building on MainActor.
    private func prepareSearchIndexForIncrementalUpdate(
        analysisGeneration expectedGeneration: UInt64?
    ) async -> IncrementalSearchPreparation {
        guard isCurrentAnalysisGeneration(expectedGeneration) else { return .unavailable }
        if isSearchIndexReady { return .ready }
        if await waitUntilSearchIndexReady() {
            return isCurrentAnalysisGeneration(expectedGeneration) ? .ready : .unavailable
        }
        guard isCurrentAnalysisGeneration(expectedGeneration) else { return .unavailable }
        let recovery = startSearchIndexBuild()
        await recovery.value
        guard isCurrentAnalysisGeneration(expectedGeneration), isSearchIndexReady else {
            return .unavailable
        }
        return .rebuilt
    }

    private func synchronizeSearchDocument(
        for item: CleanableItem,
        analysisGeneration expectedGeneration: UInt64? = nil
    ) async {
        guard case .ready = await prepareSearchIndexForIncrementalUpdate(
            analysisGeneration: expectedGeneration
        ) else { return }
        guard isCurrentAnalysisGeneration(expectedGeneration) else { return }
        let id = item.id.uuidString
        guard let token = await searchIndex.beginIncrementalUpdate(ids: [id])[id],
              isCurrentAnalysisGeneration(expectedGeneration),
              isSearchIndexReady
        else { return }
        let document = SearchDocumentFactory().makeDocument(
            item: item,
            assessmentState: assessmentStates[item.id]
        )
        guard isCurrentAnalysisGeneration(expectedGeneration), isSearchIndexReady else { return }
        let result = await searchIndex.upsertIfCurrent([
            .init(document: document, token: token),
        ])
        guard result.acceptedDocumentCount > 0 else { return }
        guard isCurrentAnalysisGeneration(expectedGeneration), isSearchIndexReady else { return }
        let query = scheduleSearchUpdate(debounced: false)
        await query?.value
    }

    private func synchronizeSearchDocuments(
        for items: [CleanableItem],
        analysisGeneration expectedGeneration: UInt64? = nil
    ) async {
        guard !items.isEmpty else { return }
        guard case .ready = await prepareSearchIndexForIncrementalUpdate(
            analysisGeneration: expectedGeneration
        ) else { return }
        guard isCurrentAnalysisGeneration(expectedGeneration) else { return }

        let tokens = await searchIndex.beginIncrementalUpdate(
            ids: items.map { $0.id.uuidString }
        )
        guard isCurrentAnalysisGeneration(expectedGeneration), isSearchIndexReady else { return }

        let assessmentSnapshot = assessmentStates
        let detached = Task.detached(priority: .utility) { () -> [SearchDocument]? in
            do {
                let factory = SearchDocumentFactory()
                var documents: [SearchDocument] = []
                documents.reserveCapacity(items.count)
                for (offset, item) in items.enumerated() {
                    if offset.isMultiple(of: 256) {
                        try Task.checkCancellation()
                    }
                    documents.append(factory.makeDocument(
                        item: item,
                        assessmentState: assessmentSnapshot[item.id]
                    ))
                }
                try Task.checkCancellation()
                return documents
            } catch {
                return nil
            }
        }
        let documents = await withTaskCancellationHandler {
            await detached.value
        } onCancel: {
            detached.cancel()
        }
        guard let documents,
              !Task.isCancelled,
              isCurrentAnalysisGeneration(expectedGeneration),
              isSearchIndexReady
        else { return }

        let updates = documents.compactMap { document in
            tokens[document.id].map {
                ResultSearchIndex.IncrementalUpdate(document: document, token: $0)
            }
        }
        let result = await searchIndex.upsertIfCurrent(updates)
        guard result.acceptedDocumentCount > 0 else { return }
        guard isCurrentAnalysisGeneration(expectedGeneration), isSearchIndexReady else { return }
        let query = scheduleSearchUpdate(debounced: false)
        await query?.value
    }

    private func isCurrentAnalysisGeneration(_ expectedGeneration: UInt64?) -> Bool {
        expectedGeneration.map { $0 == analysisGeneration } ?? true
    }

    @discardableResult
    private func startSearchIndexBuild() -> Task<Void, Never> {
        searchIndexBuildGeneration &+= 1
        let generation = searchIndexBuildGeneration
        searchIndexBuildTask?.cancel()
        isSearchIndexReady = false
        searchDocumentBuildCount += 1

        let items = allItemsStorage
        let assessmentSnapshot = assessmentStates
        let builder = searchDocumentBuilder
        let index = searchIndex
        let task = Task { @MainActor [weak self] in
            await index.beginFullBuild(generation: generation)
            guard let self,
                  !Task.isCancelled,
                  generation == self.searchIndexBuildGeneration
            else { return }

            let detached = Task.detached(priority: .userInitiated) { () -> [SearchDocument]? in
                do {
                    try Task.checkCancellation()
                    let documents = try await builder.makeDocuments(
                        items: items,
                        assessmentStates: assessmentSnapshot
                    )
                    try Task.checkCancellation()
                    return documents
                } catch {
                    return nil
                }
            }
            let documents = await withTaskCancellationHandler {
                await detached.value
            } onCancel: {
                detached.cancel()
            }

            guard generation == self.searchIndexBuildGeneration else { return }
            guard !Task.isCancelled, let documents else {
                self.isSearchIndexReady = false
                self.visibleItems = self.allItemsStorage
                return
            }

            let accepted = await index.replaceAll(documents, generation: generation)
            guard generation == self.searchIndexBuildGeneration else { return }
            guard !Task.isCancelled, accepted else {
                self.isSearchIndexReady = false
                self.visibleItems = self.allItemsStorage
                return
            }

            self.isSearchIndexReady = true
            let queryTask = self.scheduleSearchUpdate(debounced: false)
            await queryTask?.value
        }
        searchIndexBuildTask = task
        return task
    }

    // MARK: - 私有

    /// 大文件条目所在的受保护子树；其他模块的条目始终返回 nil。
    func protectedZone(for item: CleanableItem) -> LargeFileProtectedZone? {
        guard item.category == .largeFiles else { return nil }
        return largeFileProtectedZones.first { zone in
            item.path == zone.path || item.path.hasPrefix(zone.path + "/")
        }
    }

    /// 模块扫描中未能读取的位置；模块标题据此显示“N 处未能读取”。
    func scanIssues(for module: ModuleIdentifier) -> [ScanIssue] {
        results.first { $0.module == module }?.issues ?? []
    }

    /// 条目路径是否被另一已选条目覆盖（如 Rust incremental 子条目的父 target）。
    func isIncludedBySelectedParent(_ item: CleanableItem) -> Bool {
        selectionDerived.coveredBySelectedAncestor.contains(item.id)
    }
}
