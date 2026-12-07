# Search Task 3 Report — Submit only the latest result search

## 结果

- `ResultsViewModel` 现只注入一个 internal、`Sendable` 的 `ResultSearchIndexServing`；该边界同时
  提供 versioned full-build begin/conditional replace、`upsert`、`searchIDs` 与测试 metrics。
  生产默认由同一个 `ResultSearchIndex` actor 负责发布和查询，不再允许 publisher/query 指向两个
  不同 index。
- 每个 text/filter/minimum-size/sort/reset/index-ready requery 都单调推进 `searchGeneration`，并在
  调度时捕获完整 value `ResultSearchQuery`；actor query 返回后只有未取消且 generation、index
  readiness、build generation 都仍匹配的任务可以提交 `visibleItems`。
- production debounce 通过 internal `ProductionResultSearchDebouncer` 固定等待 150 ms。测试使用
  continuation-based debouncer actor，无 timing sleep。
- `resetFilters()` 在批量写七个属性时抑制各自 `didSet`，最后只推进一次 generation、只调度一次
  query，并立即使旧 in-flight query 的提交资格失效。
- `updateSearchResultsImmediatelyForTesting()` 复用同一 captured generation/commit 流水线，仅跳过
  debounce；`waitForSearchToSettleForTesting()` 通过 MainActor in-flight counter/continuation 等待
  当前及被取代 query task 退出。
- query task 等待共享 `searchIndexBuildTask.value`，取消 query 不传播取消到 detached document
  build。初始 build 成功后以 non-debounced generation 自动提交当时最新 query。
- actor 返回 ID 后仅使用 Task 2 初始化时构建的 immutable lookup 做 `compactMap`，保持返回顺序并
  忽略未知 ID；不构建文档/engine/dictionary，不调用 AI，不改变 selection。

## Changed files

- `Sources/MacCleanerApp/Features/Results/ResultsViewModel.swift`
- `Tests/MacCleanerAppTests/ResultsSearchGenerationTests.swift`
- `Tests/MacCleanerAppTests/ResultsSearchResponsivenessTests.swift`
- `MacCleaner.xcodeproj/project.pbxproj`（仅新增 generation test source membership）
- `.superpowers/sdd/search-task-3-report.md`

`xcodegen generate` 后本地 package reference 一度被改成 worktree basename；该环境噪声已反向恢复，
project diff 只保留新测试文件的 4 行 membership，`project.yml` 未修改。

## TDD RED → GREEN

先新增真实 App target 的 `ResultsSearchGenerationTests.swift`，其中 wished-for test doubles 直接遵循
统一 service/debounce 边界，再运行：

```text
xcodebuild test -project MacCleaner.xcodeproj -scheme MacCleanerApp \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO \
  -only-testing:MacCleanerAppTests/ResultsSearchGenerationTests
```

RED 为确定性编译失败：缺少 `ResultSearchDebouncing`、`ResultSearchIndexServing`，以及对应 ViewModel
注入、generation/settle API。新测试文件已进入 Xcode test Sources 并实际编译，不是 SwiftPM 零测试。

最小实现后新 suite 为 7 tests / 1 suite PASS：

1. old query 已进入 actor 并停在 continuation；new query 先返回，释放 old 后等待全部 task settle，
   old 不能覆盖 latest visible IDs；test service 故意忽略 task cancellation。
2. 三次连续 text change 分别进入受控 debounce gate；一次释放后 actor 只收到最终文本。
3. 七个 query 维度逐次调度并取消前项；actor 只收到一个完整 captured value，逐字段断言 text、
   modules、risks、recommendations、assessment statuses、minimum size 与 sort。
4. non-default filter query 被阻塞后执行 reset；generation 精确 `+1`，actor 精确收到 old + 一个
   reset query，old 迟到不能覆盖 reset 结果，selection 保持。
5. text/filter/sort/reset 前后 full-build、batch-upsert、normalization 与 document-build metrics 不变，
   AI call count 为 0，selection 不变。
6. actor 返回 `[itemC, unknown, itemA]` 时 ViewModel 精确发布 `[itemC, itemA]`。
7. 初始 document builder 被阻塞时替换 pre-ready query；释放后 builder 未观察到 cancellation，
   full build/document build 各一次，并自动只查询最新 pre-ready value。

## 并发设计

- `scheduleSearchUpdate` 在 MainActor 同步递增 generation、捕获 query value、取消前一 query task，
  再创建新 task；mutable filter state 不跨 debounce/readiness/actor await 被重新读取。
- query commit 使用四重门禁：task 未取消、query generation 仍最新、index 仍 ready、等待后捕获的
  build generation 未变化。actor 即使忽略 cancellation 并迟到返回也无法越过门禁。
- search 与 full build 使用同一 service existential，但两个 generation 独立：build generation
  继续在 Core actor 内实现 Task 2 latest-wins；search generation 只控制 MainActor query UI commit。
- build completion 会创建一个新的 immediate query generation 并取消旧 pre-ready waiter；旧 waiter
  只 await shared unstructured build task，不拥有也不取消它。
- settle helper 的 in-flight counter 包含 debouncing、readiness-waiting、actor-waiting 与 superseded
  tasks，测试可在释放所有 gates 后确定性确认不再有迟到 UI commit。

## Fresh verification

- `ResultsSearchGenerationTests`：7 tests / 1 suite，PASS（真实 Xcode selector）。
- Task 2 App regressions：28 tests / 3 suites，PASS（responsiveness 14、search 6、AI 8）。
- `swift test --filter SearchDocumentFactoryTests`：3 tests / 1 suite，PASS。
- `swift test --filter ResultSearchIndexTests`：9 tests / 1 suite，PASS。
- `swift build`：PASS。
- `git diff --check` 与 staged diff-check：提交前执行，见最终验证记录。

未运行无筛选 tests；没有访问真实 Home/Trash、网络、shell 或 Keychain。

## 范围与剩余边界

- Task 4 assessment incremental upsert 尚未实现；AI 状态变化仍按 Task 2 使用 detached full refresh。
- 未实现 Task 5 benchmark/benchmark gate，未修改搜索权重、Core engine、扫描、删除或 API-key 存储。
- 本任务提交主题为 `App: submit only the latest result search`。Git commit 无法在自身内容中记录最终
  自哈希；解析出的 SHA 与提交后 clean/dirty 状态记录在交接回复中。
