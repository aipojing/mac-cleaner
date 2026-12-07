# Result Search Pipeline Implementation Plan

> **For Codex:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task.

**Goal:** 让结果页只在首次进入和 AI 状态变化时构建搜索文档；普通输入、筛选和排序全部在非 MainActor 的索引中执行，并保证快速连续查询只提交最新结果。

**Architecture:** Core 新增 ResultSearchIndex actor，保存稳定顺序的 SearchDocument 数组、ID 位置和 ResultSearchEngine。ResultsViewModel 初始化时缓存 allItems 和 itemBySearchID，在 detached task 中构建文档一次，再交 actor 建索引。查询使用 150ms debounce + generation，actor 只返回 ID；MainActor 做 O(匹配数) 映射。AI 单项变化 upsert 一项，缓存批量加载后 batch upsert，不做全量重建。索引不访问文件系统、不调用 AI、不持久化。

**Tech Stack:** Swift 5.9、Swift Concurrency actors/tasks、SwiftUI Observation、Swift Testing、MacCleanerBenchmarks。

**Dependency:** 可独立于扫描与删除计划执行；最终全量验证应在其他三个计划后运行。

**Out of Scope:** 不修改 API Key 的 UserDefaults 存储，不接入 Keychain；不修改模块失败展示语义；搜索索引不持久化。

---

## Task 1: 建立可增量更新的 ResultSearchIndex actor

**Files:**
- Create: Sources/MacCleanerCore/Services/ResultSearchIndex.swift
- Modify: Sources/MacCleanerCore/Services/ResultSearchEngine.swift
- Modify: Sources/MacCleanerCore/Models/SearchDocument.swift
- Create: Tests/MacCleanerTests/Services/ResultSearchIndexTests.swift
- Modify: Tests/MacCleanerTests/Services/ResultSearchEngineTests.swift

**Step 1: 写失败测试**

~~~swift
@Test func queriesDoNotRebuildDocuments() async {
    let index = ResultSearchIndex()
    await index.replaceAll(makeDocuments(count: 1_000))
    let before = await index.metrics

    for query in ["cache", "npm", "构建", "docker"] {
        _ = await index.searchIDs(.init(text: query))
    }

    let after = await index.metrics
    #expect(after.fullBuildCount == before.fullBuildCount)
    #expect(after.documentNormalizationCount == before.documentNormalizationCount)
    #expect(after.queryCount == before.queryCount + 4)
}

@Test func batchUpsertPreservesStableOrder() async {
    let index = ResultSearchIndex()
    await index.replaceAll([doc("a"), doc("b"), doc("c")])
    await index.upsert([updatedDoc("b"), doc("d")])
    #expect(await index.allIDs == ["a", "b", "c", "d"])
}
~~~

另测：

- replaceAll 去重 ID，首次出现决定稳定位置，最后一个值决定内容。
- upsert 已有 ID 原位更新，新 ID 追加。
- remove 删除位置后稳定顺序仍确定。
- relevance/actionability/size 结果与直接 ResultSearchEngine 完全相同。
- 空查询仍应用筛选和排序。
- actor 并发 query/upsert 不崩溃、不返回重复 ID。

**Step 2: 运行测试确认失败**

Run: swift test --filter ResultSearchIndexTests

Expected: ResultSearchIndex 不存在。

**Step 3: 实现索引**

~~~swift
public actor ResultSearchIndex {
    public struct Metrics: Sendable, Equatable {
        public let fullBuildCount: Int
        public let batchUpsertCount: Int
        public let documentNormalizationCount: Int
        public let queryCount: Int
    }

    private var orderedIDs: [String] = []
    private var documentsByID: [String: SearchDocument] = [:]
    private var engine = ResultSearchEngine(documents: [])
    private var metricsStorage = Metrics.zero

    public func replaceAll(_ documents: [SearchDocument])
    public func upsert(_ documents: [SearchDocument])
    public func remove(ids: Set<String>)
    public func searchIDs(_ query: ResultSearchQuery) -> [String]
    public var allIDs: [String] { get }
    public var metrics: Metrics { get }
}
~~~

实现规则：

- replaceAll 和 upsert 后才按 orderedIDs 重建 engine；query 不重建数组、文档或 ID dictionary。
- documentNormalizationCount 统计进入 replace/upsert 的文档数，因为 SearchDocument init 已完成规范化。
- searchIDs 只映射 engine.search(query).map(\.id)。
- ResultSearchEngine 继续是纯内存、稳定排序；固定权重不变。
- SearchDocument 增加 replacingAssessment(state:) 工厂，保留 basename/path/tags/bundle/module/size，只重新规范化 AI 文本和状态。

**Step 4: 运行测试**

Run: swift test --filter ResultSearchIndexTests && swift test --filter ResultSearchEngineTests

Expected: PASS。

**Step 5: Commit**

Run: git add Sources/MacCleanerCore/Services/ResultSearchIndex.swift Sources/MacCleanerCore/Services/ResultSearchEngine.swift Sources/MacCleanerCore/Models/SearchDocument.swift Tests/MacCleanerTests/Services/ResultSearchIndexTests.swift Tests/MacCleanerTests/Services/ResultSearchEngineTests.swift && git commit -m "Core: add incremental result search index"

## Task 2: 首次文档构建移出 MainActor

**Files:**
- Create: Sources/MacCleanerCore/Services/SearchDocumentFactory.swift
- Modify: Sources/MacCleanerApp/Features/Results/ResultsViewModel.swift
- Modify: Tests/MacCleanerTests/ViewModels/ResultsViewModelTests.swift
- Create: Tests/MacCleanerTests/ViewModels/ResultsSearchResponsivenessTests.swift

**Step 1: 写失败测试**

覆盖：

- ViewModel 初始化后 visibleItems 立即等于全部条目。
- 10,000 条索引构建期间 MainActor heartbeat 能继续执行。
- 初始文档只构建一次。
- itemBySearchID 只在 init 构建一次。
- 索引未就绪时输入查询不会在 MainActor fallback 重建，完成后自动应用最新查询。
- 搜索从不调用 AI service，不改变 selectedItemIDs。

测试入口改成 async：

~~~swift
viewModel.searchText = "cache"
await viewModel.updateSearchResultsImmediatelyForTesting()
#expect(viewModel.visibleItems.map(\.id) == expectedIDs)
~~~

**Step 2: 运行测试确认失败**

Run: swift test --filter ResultsSearchResponsivenessTests

Expected: 当前 updateVisibleItems 在 MainActor 每次 flatMap、map SearchDocument、建 dictionary 并全量搜索。

**Step 3: 提取纯值 factory**

~~~swift
public struct SearchDocumentFactory: Sendable {
    public init() {}

    public func makeDocument(
        item: CleanableItem,
        assessmentState: AIAssessmentState?
    ) -> SearchDocument
}
~~~

完全复用当前字段映射：

- id = item.id.uuidString。
- basename = path last component。
- tags = evidenceTags + displayName。
- bundleIdentifier 暂为 nil。
- aiText = summary + explanation + evidence。
- module/allocated size/assessment facts 保持现状。

Factory 不访问文件系统或 AI。

**Step 4: 重构 ViewModel 初始化与缓存**

新增：

~~~swift
private let allItemsStorage: [CleanableItem]
private let itemBySearchID: [String: CleanableItem]
private let searchIndex: ResultSearchIndex
private var searchIndexBuildTask: Task<Void, Never>?
private var isSearchIndexReady = false
private var searchGeneration: UInt64 = 0
~~~

init：

- allItemsStorage = results.flatMap(\.items) 一次。
- itemBySearchID = Dictionary 一次。
- visibleItems = allItemsStorage。
- 启动 Task，内部用 Task.detached(priority: .userInitiated) 构建初始 SearchDocument；detached 只捕获 Sendable 的 items/state snapshot 和 SearchDocumentFactory。
- await searchIndex.replaceAll(documents) 后回 MainActor 标记 ready，并立即调度当前最新 query。
- allItems 属性只返回 allItemsStorage，不再每次 flatMap。

失败策略：detached task 被取消或抛错时 visibleItems 保持全部，isSearchIndexReady false；允许 refreshSearchIndex() 重试，绝不能回到主线程全量构建。

**Step 5: 运行测试**

Run: swift test --filter ResultsSearchResponsivenessTests && swift test --filter ResultsViewModelTests

Expected: PASS。

**Step 6: Commit**

Run: git add Sources/MacCleanerCore/Services/SearchDocumentFactory.swift Sources/MacCleanerApp/Features/Results/ResultsViewModel.swift Tests/MacCleanerTests/ViewModels/ResultsViewModelTests.swift Tests/MacCleanerTests/ViewModels/ResultsSearchResponsivenessTests.swift && git commit -m "App: build result search documents off the main actor"

## Task 3: 查询使用 debounce、actor 和 generation 提交

**Files:**
- Modify: Sources/MacCleanerApp/Features/Results/ResultsViewModel.swift
- Modify: Tests/MacCleanerTests/ViewModels/ResultsViewModelTests.swift
- Create: Tests/MacCleanerTests/ViewModels/ResultsSearchGenerationTests.swift

**Step 1: 写失败测试**

~~~swift
@Test func staleSlowQueryCannotOverwriteLatestQuery() async {
    let index = ControllableResultSearchIndex()
    let viewModel = makeViewModel(index: index)

    viewModel.searchText = "old"
    index.blockNextQuery()
    viewModel.searchText = "new"
    index.returnIDs(for: "new", ids: [newID])
    index.releaseOldQuery(ids: [oldID])

    await viewModel.waitForSearchToSettleForTesting()
    #expect(viewModel.visibleItems.map(\.id) == [newUUID])
}
~~~

再断言：

- 150ms 内连续输入只执行最后一次 query。
- resetFilters 产生新 generation，旧结果不能回来。
- query/filters/sort 变化均不触发 document build。
- visibleItems 映射顺序与 actor ID 顺序一致。
- 取消 searchTask 不取消共享 index build。

**Step 2: 运行测试确认失败**

Run: swift test --filter ResultsSearchGenerationTests

Expected: 当前任务虽取消，但没有独立 generation，且搜索仍同步执行。

**Step 3: 实现查询流水线**

scheduleSearchUpdate：

1. searchGeneration &+= 1，捕获 generation 和 ResultSearchQuery 值。
2. 取消旧 query task。
3. 新 Task 先 sleep 150ms。
4. await ensureSearchIndexReady()；等待期间 visibleItems 保持当前值。
5. let ids = await searchIndex.searchIDs(query)。
6. 回到 MainActor 检查 !Task.isCancelled && generation == searchGeneration。
7. visibleItems = ids.compactMap { itemBySearchID[$0] }。

测试 helper：

~~~swift
func updateSearchResultsImmediatelyForTesting() async {
    searchTask?.cancel()
    searchGeneration &+= 1
    let generation = searchGeneration
    await ensureSearchIndexReady()
    let ids = await searchIndex.searchIDs(currentSearchQuery)
    guard generation == searchGeneration else { return }
    visibleItems = ids.compactMap { itemBySearchID[$0] }
}
~~~

resetFilters 先抑制 didSet 的重复调度，批量改字段后只提交一次 query；selectedItemIDs 不变。

为便于确定性测试，ViewModel 依赖内部 ResultSearchIndexServing 协议，生产 ResultSearchIndex 遵循；协议只包含 replaceAll/upsert/searchIDs。

**Step 4: 运行测试**

Run: swift test --filter ResultsSearchGenerationTests && swift test --filter ResultsViewModelTests

Expected: PASS。

**Step 5: Commit**

Run: git add Sources/MacCleanerApp/Features/Results/ResultsViewModel.swift Tests/MacCleanerTests/ViewModels/ResultsViewModelTests.swift Tests/MacCleanerTests/ViewModels/ResultsSearchGenerationTests.swift && git commit -m "App: submit only the latest result search"

## Task 4: AI 状态变化只做增量 upsert

**Files:**
- Modify: Sources/MacCleanerApp/Features/Results/ResultsViewModel.swift
- Modify: Tests/MacCleanerTests/ViewModels/ResultsViewModelTests.swift
- Modify: Tests/MacCleanerTests/Services/AIAnalysisCoordinatorTests.swift
- Create: Tests/MacCleanerTests/ViewModels/ResultsSearchAIUpsertTests.swift

**Step 1: 写失败测试**

覆盖：

- loadCachedAssessments 对 N 项只调用一次 batch upsert，不 full replace。
- analyzeItem/reanalyzeItem 的 loading 和终态只 upsert 目标 item。
- analyzeMissingItems 的 loading batch 和完成 batch 各一次 upsert，不逐项重建全部文档。
- cancelAIAnalysis 只 upsert 原 loading 集合。
- AI summary 可被搜索；AI 更新后旧 query 自动重新提交。
- 搜索本身不触发 analyze/states 网络调用。
- AI 更新不改变 selectedItemIDs。

**Step 2: 运行测试确认失败**

Run: swift test --filter ResultsSearchAIUpsertTests

Expected: 当前每次 AI 状态更新都调用 updateVisibleItems，全量重建所有 SearchDocument。

**Step 3: 实现增量同步 helper**

所有 AI 方法先 await ensureSearchIndexReady()，再通过两个 helper 更新：

~~~swift
private func upsertSearchDocument(for item: CleanableItem) async {
    let document = SearchDocumentFactory().makeDocument(
        item: item,
        assessmentState: assessmentStates[item.id]
    )
    await searchIndex.upsert([document])
    scheduleImmediateSearchForCurrentQuery()
}

private func upsertSearchDocuments(for items: [CleanableItem]) async {
    let states = assessmentStates
    let documents = await Task.detached(priority: .utility) {
        let factory = SearchDocumentFactory()
        return items.map {
            factory.makeDocument(item: $0, assessmentState: states[$0.id])
        }
    }.value
    await searchIndex.upsert(documents)
    scheduleImmediateSearchForCurrentQuery()
}
~~~

规则：

- 单项 loading/完成分别 upsert 单项。
- 批量状态先在 assessmentStates 写完，再一次 batch upsert。
- loadCachedAssessments 不在 for loop 中触发搜索。
- refresh query 使用新 generation，避免旧搜索覆盖 AI 新状态。
- batch task 取消时不提交部分文档。

**Step 4: 运行测试**

Run: swift test --filter ResultsSearchAIUpsertTests && swift test --filter ResultsViewModelTests && swift test --filter AIAnalysisCoordinatorTests

Expected: PASS。

**Step 5: Commit**

Run: git add Sources/MacCleanerApp/Features/Results/ResultsViewModel.swift Tests/MacCleanerTests/ViewModels/ResultsViewModelTests.swift Tests/MacCleanerTests/ViewModels/ResultsSearchAIUpsertTests.swift Tests/MacCleanerTests/Services/AIAnalysisCoordinatorTests.swift && git commit -m "App: incrementally update AI search documents"

## Task 5: 扩展 10,000 条 Release 基准

**Files:**
- Modify: Benchmarks/MacCleanerBenchmarks/main.swift
- Create: Tests/MacCleanerTests/Services/ResultSearchPerformanceContractTests.swift
- Modify: README.md

**Step 1: 重构 benchmark suite 参数**

保留现有 10,000 文档、20 查询、固定 seed，并在 --suite search 输出：

~~~json
{"suite":"search","documents":10000,"queries":20,"build_ms":42.1,"batch_upsert_ms":3.7,"p50_ms":2.4,"p95_ms":5.8,"stable_order":true,"full_builds":1,"normalizations_during_queries":0}
~~~

执行流程：

1. 计时生成 SearchDocument + index.replaceAll。
2. 预热 5 轮。
3. 批量更新固定 1,000 个 AI 文档并计时 upsert。
4. 两轮运行相同 20 queries。
5. 断言两轮 ID 顺序一致。
6. 断言 query 期间 documentNormalizationCount 增量为 0。

硬门槛：

- p95 <= 100ms。
- stable_order true。
- full_builds == 1。
- normalizations_during_queries == 0。

build_ms 与 batch_upsert_ms 先作为观测值输出，不设跨硬件绝对阈值。

**Step 2: 运行 Release 基准**

Run: swift run -c release MacCleanerBenchmarks --suite search

Expected: exit 0，JSON 含 build/upsert/query 指标。

**Step 3: 运行全部搜索测试**

Run: swift test --filter Search

Expected: PASS。

**Step 4: Commit**

Run: git add Benchmarks/MacCleanerBenchmarks/main.swift Tests/MacCleanerTests/Services/ResultSearchPerformanceContractTests.swift README.md && git commit -m "Benchmarks: measure result search build and updates"

## Task 6: 最终交叉验证

**Files:**
- No production file changes expected.

**Step 1: 静态检查主线程旧路径已消失**

Run: rg -n "ResultSearchEngine\\(|searchDocuments\\(for:|Dictionary\\(items\\.map" Sources/MacCleanerApp/Features/Results/ResultsViewModel.swift

Expected: 0 matches。

Run: rg -n "updateVisibleItems\\(\\)" Sources/MacCleanerApp/Features/Results/ResultsViewModel.swift

Expected: 0 matches；统一走异步 query/upsert helper。

**Step 2: 新鲜全量验证**

Run: swift build

Run: swift test

Run: swift run -c release MacCleanerBenchmarks --suite search

Run: swift run -c release MacCleanerBenchmarks --suite traversal

Run: swift run -c release MacCleanerBenchmarks --suite applications

Run: xcodegen generate && xcodebuild test -project MacCleaner.xcodeproj -scheme MacCleanerApp -destination 'platform=macOS'

Expected: 全部 exit 0；搜索两轮稳定、扫描计数满足门槛。

**Step 3: 手工冒烟（不删除）**

打开 Results 页面，用 10,000 条 fixture 或 debug 数据快速输入“c → ca → cac → cache”，同时切换 risk/recommendation/sort。确认列表无明显主线程卡顿，最终结果对应 cache；选择状态不变化；无 AI 网络请求。

打开 Applications 页面完成一次扫描后快速切换应用，确认无“正在扫描残留”闪烁和新增文件系统计数。不要点击实际清理或卸载。

**Step 4: Final commit only if verification caused doc updates**

Run: git status --short

Expected: 只有计划内文件；.workbuddy/ 与 .worktrees/ 保持未跟踪且不加入提交。
