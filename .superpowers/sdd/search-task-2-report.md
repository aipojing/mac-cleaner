# Search Task 2 Report — Result search document build off MainActor

## 结果

- Core 新增 public、纯值、`Sendable` 的 `SearchDocumentFactory`，逐字段保留原有
  `CleanableItem + AIAssessmentState` 到 `SearchDocument` 的映射；不访问文件系统、shell、
  网络或 AI service。
- `ResultsViewModel` 初始化时只执行一次 `results.flatMap(\.items)`，把条目保存在不可变
  `allItemsStorage`，并只构造一次 `itemBySearchID`；选择、空间计算、模块读取及搜索 ID 映射
  后续均复用缓存。
- 初始化立即把全部缓存条目赋给 `visibleItems`，随后以
  `Task.detached(priority: .userInitiated)` 构建文档，再把完整 snapshot 交给 session-only
  `ResultSearchIndex` actor。
- 搜索索引未 ready 时不在 MainActor 构建文档、engine 或 dictionary，也不做同步 fallback；
  构建完成后自动提交当时最新 query。
- `updateSearchResultsImmediatelyForTesting()` 已改为 async index 路径；受控失败保留全量列表
  与 not-ready 状态，`refreshSearchIndex()` 可重试。
- assessment 驱动的中间阶段 full refresh 同样使用 detached 文档构建。Round 1 后，build
  generation 的登记与 conditional replace 在 `ResultSearchIndex` actor 内线性化；取消状态也在
  接受点检查，旧 assessment snapshot 不能覆盖新的 actor snapshot。

## Changed files

- `Sources/MacCleanerCore/Services/SearchDocumentFactory.swift`
- `Sources/MacCleanerCore/Services/ResultSearchIndex.swift`
- `Sources/MacCleanerApp/Features/Results/ResultsViewModel.swift`
- `Tests/MacCleanerTests/Services/SearchDocumentFactoryTests.swift`
- `Tests/MacCleanerTests/Services/ResultSearchIndexTests.swift`
- `Tests/MacCleanerAppTests/ResultsSearchResponsivenessTests.swift`
- `MacCleaner.xcodeproj/project.pbxproj`（仅新增 App test source membership）
- `.superpowers/sdd/search-task-2-report.md`

运行 `xcodegen generate` 后，生成器还把本地 Swift package reference 名称改成了 worktree
basename；该 4 行环境噪声已反向恢复，project diff 只保留新测试文件的 4 行 membership。
`project.yml` 未修改。

## TDD RED → GREEN

### Core factory

先写 3 个字段 parity 测试，再运行：

```text
swift test --filter SearchDocumentFactoryTests
```

RED 为确定性编译失败：`cannot find 'SearchDocumentFactory' in scope`。实现纯值 factory 后，
3 tests / 1 suite PASS，覆盖 nil、loading/failed with previous 及无 previous 状态。

### App responsiveness

先新增 `ControlledResultSearchDocumentBuilder` actor，用 continuation gate/counter 控制构建开始、
释放、失败和结束，再使用真实 App Xcode test target 运行：

```text
xcodebuild test -project MacCleaner.xcodeproj -scheme MacCleanerApp \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO \
  -only-testing:MacCleanerAppTests/ResultsSearchResponsivenessTests
```

RED 为确定性编译失败：缺少 `ResultSearchDocumentBuilding`、`SearchDocumentFactory` 及
ViewModel 注入/async seam。测试文件已由 xcodeproj source membership 实际编译，不是 SwiftPM
零测试。实现后 6 tests / 1 suite PASS，覆盖：

1. 10,000 条受控构建期间 `visibleItems` 立即为全量且 MainActor heartbeat 在 release 前运行；
2. 初始文档、ID lookup、index full replace 各一次，查询只复用 snapshot；
3. pre-ready 最新 query 无同步 fallback，release 后自动应用；
4. 构建失败保留全量/not-ready，refresh 成功重试；
5. refresh 取消旧构建，旧 snapshot 不覆盖 retry；
6. 旧 assessment full build 不覆盖更新状态，缓存 AI 文本仍可搜索且无 AI 请求。

### Round 1 race hardening

审查指出的 3 个 Important 均先加入确定性测试并观察旧实现失败：

1. **Actor publish acceptance**：Core wished-for API 首先以缺少 `beginFullBuild` 和 generation
   overload 编译失败。随后 self-cancelled latest-generation publish 在旧实现中仍被接受，导致
   `fullBuildCount == 1`。App 的 publish gate 把 generation 1 阻塞在 actor replace 前，让
   generation 2 先成功或受控失败，再释放旧 publish。
2. **Filtered subset failure**：初始 ready 并查询出 1 条后让第二次 build 抛错；旧实现实际仍为
   1 条，期望 immutable 全量 2 条，测试确定性失败。
3. **AI pre-network cancellation**：分别把 single analyze、reanalyze、batch analyze 阻塞在
   loading snapshot refresh，完成 cancel 后再释放。旧实现三条均使 `analysisCallCount` 增为 1，
   single/reanalyze 还把已恢复的旧状态覆盖为 fresh。

GREEN 后：

- actor 的 `beginFullBuild(generation:)` 单调登记最新 generation；
  `replaceAll(_:generation:)` 在同一 actor 隔离域核对 generation 与 task cancellation，拒绝项不改
  snapshot 或 metrics。新 generation 即使没有文档可发布也已使旧 generation 永久失效。
- 只有当前 generation 的失败/取消能把 UI 恢复为 `allItemsStorage` + not-ready；被取代任务不能
  回写 UI，成功 retry 自动重用当前 query。
- single/reanalyze/batch 在 pre-network refresh 前捕获 `analysisGeneration`，refresh 返回后复核；
  single/reanalyze 以及 batch 原有路径均在 service 返回后再次复核，取消后不请求、不回写，
  assessment previous 与 selection 保持不变。

### Round 2 cancellation delivery

Round 2 确认 ViewModel generation guards 能保护页面状态，但 service cancellation 仍排在一次完整
search refresh 之后。先新增 gate：single analyze 的 build 2 与 cancel 自己触发的 build 3 同时阻塞，
在不释放 build 3 时检查 service。旧顺序确定性得到 `cancelCallCount == 0`，而契约要求 1。

修复后 `cancelAIAnalysis()` 的顺序为：

1. 递增 `analysisGeneration`，回退 loading assessment 与 batch UI 状态；
2. 立即 `await aiService.cancelCurrentAnalysis()`，使 coordinator generation/network cancel 不依赖
   搜索文档构建时延；
3. 再 `await refreshSearchIndex()` 同步回退后的 assessment snapshot。

同一测试在 build 3 仍被 continuation 阻塞时已观察到 service cancel，随后逐一释放 build 3/2，
验证 index ready、旧 assessment 可搜索、旧 analyze 不发新请求且 selection 不变。

另新增真正的 `ControlledInFlightAIService`：`analyze` 已开始并停在 response continuation 后才执行
cancel，随后仍返回模拟的迟到 fresh assessment。ViewModel post-service generation guard 拒绝该响应；
旧 assessment 与对应搜索 token 保留，迟到 token 无结果，selection 不变，index full-build count
在迟到响应前后相同。该覆盖直接锁定了 single 路径，并与 Round 1 的 single/reanalyze/batch
pre-network tests 共同约束共享取消语义。

同时把 `refreshSearchIndex()` 注释改为当前事实：current build failure 恢复完整 cached list 且
not-ready；superseded build 不写 UI。

## 并发设计

- `ResultsViewModel` 只在 MainActor 捕获 immutable、`Sendable` 的 item 数组、assessment dictionary、
  builder 和 index actor reference；文档 normalization 在 user-initiated detached task 中执行。
- 默认 builder 每 256 项及返回前检查 cancellation，测试 builder 用 actor + continuation 提供无
  sleep 的确定性 gate。
- 每次 build 递增 generation 并取消上一个 task；index actor 先登记该 generation，再在同一 actor
  隔离域条件接受 snapshot。MainActor 的后置 generation 检查只负责 UI 发布，不再承担修复已发生
  actor mutation 的职责。
- 查询只从 actor 获取 ID，再用初始化时的 immutable lookup 做 O(匹配数) 映射；搜索、筛选、
  排序不访问 AI，也不修改 selection。

## Fresh verification

- `swift test --filter SearchDocumentFactoryTests`：3 tests / 1 suite，PASS。
- `swift test --filter ResultSearchIndexTests`：9 tests / 1 suite，PASS。
- App 定向 `xcodebuild`（responsiveness + existing search + existing AI）：
  28 tests / 3 suites，PASS；其中 responsiveness 为 14 tests，既有 suites 为 14 tests。
- `swift build`：PASS。
- `git diff --check` 与 staged diff-check：提交前执行，见最终验证记录。

没有运行无筛选测试，没有访问真实 Home/Trash、网络、shell 或 Keychain。

## 范围与剩余边界

- 未实现 Task 3 的完整 query generation/debounce commit protocol；本次只保留 150 ms debounce，
  并加入 build generation 所需的最小 stale-build 防护。
- 未实现 Task 4 的 assessment incremental upsert；assessment 改变仍触发 detached full refresh。
- 未接持久化、文件系统或 AI 到搜索管线，未修改搜索权重、删除、扫描或 API-key 存储。
- 初始实现提交为 `6e9c232c627dbd72fe3883c1ca8279cc2a488248`，主题
  `App: build result search documents off the main actor`。Round 1 修复主题为
  `App: harden result search build races`，提交为
  `ae1b047c8086f390c597caaece57f69db3b0ed45`。Round 2 修复主题为
  `App: prioritize AI cancellation over search refresh`；其最终自哈希与提交后状态记录在交接回复中。
