# Search Task 4 Report — Incrementally update AI search documents

## 结果

- `ResultsViewModel` 的正常 assessment 更新不再调用 `refreshSearchIndex()`：缓存加载、单项分析、
  重查、批量分析和取消回退都通过同一个 `ResultSearchIndexServing` 实例执行增量 `upsert`。
- 单项 loading/terminal 各发布一个单文档 batch；批量状态先全部写完，再在 utility detached task 中
  构建完整 batch，检查 task cancellation 与 analysis generation 后只调用一次 `upsert`。
- 每个成功 upsert 都复用 Task 3 的 `scheduleSearchUpdate(debounced: false)`，立即推进
  `searchGeneration`、取消旧 query，并受 Task 3 的 cancellation/search generation/readiness/build
  generation 提交门禁保护。
- 增量同步先等待共享 initial/current build，绝不取消它。如果当前 full build 已失败，则只复用现有
  detached/versioned full-build recovery，以最新 assessment snapshot 重试；成功 recovery 已包含最新
  文档，因此不再重复 upsert。
- `cancelAIAnalysis()` 先推进 analysis generation、精确捕获 loading IDs、回退 UI/batch 状态，再
  `await aiService.cancelCurrentAnalysis()`，最后只对先前 loading 的条目做一次 batch upsert；空集合
  是严格 no-op。
- loading/pre-network 同步在所有 suspension 后重查 analysis generation，因此取消后不发 AI 请求、
  不发布 terminal 状态。post-service guard 是 terminal UI 状态的 commit point；一旦 terminal 状态已
  同步写入 MainActor，其匹配的 upsert/query 会完成，即使随后取消到达，也不会造成 UI 与索引分裂。
- Round 1 修复把 incremental latest-wins 的最终接受判定放进真实 `ResultSearchIndex` actor：
  ViewModel 在构建单项/批量文档前，按目标 ID 登记 actor-issued token；token 同时携带 per-ID revision
  与 full-build epoch。actor 只接受每个 ID 当前 revision 且 epoch 当前的文档，不同 ID 互不失效。
- 新 full build 在 actor 接受 `beginFullBuild` 时立即推进 epoch，成功 full replace 再关闭 build 期间可能
  取得的 token；因此旧 incremental 无法迟到污染新 snapshot。accepted batch 仍只重建一次 engine；
  partial batch 只统计 accepted 文档，空/全拒绝不改 metrics，ViewModel 也不触发 query。

## Changed files

- `Sources/MacCleanerApp/Features/Results/ResultsViewModel.swift`
- `Sources/MacCleanerCore/Services/ResultSearchIndex.swift`
- `Tests/MacCleanerAppTests/ResultsSearchAIUpsertTests.swift`
- `Tests/MacCleanerAppTests/ResultsSearchGenerationTests.swift`
- `Tests/MacCleanerAppTests/ResultsSearchResponsivenessTests.swift`
- `Tests/MacCleanerTests/Services/ResultSearchIndexTests.swift`
- `MacCleaner.xcodeproj/project.pbxproj`（仅新增 Task 4 test source membership）
- `.superpowers/sdd/search-task-4-report.md`

运行 `xcodegen generate` 后，环境曾把 local package display name 改成 linked-worktree basename；已恢复
为既有 `mac-cleaner`，最终 project diff 仅保留新测试文件的四行 membership，`project.yml` 未修改。

## TDD RED → GREEN

先创建并加入真实 Xcode App test target 的 `ResultsSearchAIUpsertTests.swift`，执行：

```text
xcodebuild test -project MacCleaner.xcodeproj -scheme MacCleanerApp \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO \
  -only-testing:MacCleanerAppTests/ResultsSearchAIUpsertTests
```

首组 RED 为 10 tests / 1 suite 中 34 个预期断言失败：缓存/单项/重查/批量路径的 upsert batch 为空，
`batchUpsertCount == 0`，且 `fullBuildCount`、ViewModel document-build count 随每次 AI 状态变化增加；
cancel 的确定性 mutation seam 观察到 `.fullReplace` 而非 `.upsert`。测试文件已被真实 App target 编译和
执行，不是 SwiftPM 零测试。

最小实现后补做一次竞态自审，并先写 `terminal state commit → blocked upsert → cancel` 回归；它确定性
RED 为 assessment 已是 terminal、index upsert 最终完成，但 query 未重提导致 visible 为空。将
post-service generation check 明确为 terminal commit point 后 GREEN。

Round 1 先新增 actor revision/full-build epoch 与 App backing-before-mutation gates。首次 RED
`swift test --filter ResultSearchIndexTests` 确定性编译失败：`ResultSearchIndex` 尚无
`beginIncrementalUpdate`/conditional upsert API；review diagnostic 的同 ID seam 同时已证明旧 loading
最终覆盖 cached。最小 token 接受协议完成后，旧 loading 释放得到 accepted count 0，actor metrics、
engine snapshot 与 query generation 均保持 cancel 后状态。

最终新 suite 为 12 tests / 1 suite PASS，覆盖：

1. N 项缓存只做一次 states lookup、一次 N 文档 upsert，缓存文本/risk/status 立即可查。
2. analyze loading 与 terminal 各一个单文档 upsert；选择不变、无额外 full build。
3. reanalyze failure 的 loading/failed 文档均保留 previous AI 事实，failed filter 精确命中。
4. 12 个候选只分析前 10 个，loading 10 与 terminal 10 各一次原子 batch，不逐项发布。
5. cancel 自身同步被阻塞时，service cancel 已先送达；只发布原 loading IDs，replacement 状态精确。
6. 真正 in-flight AI response 在取消后迟到，不写状态、不增加 terminal upsert。
7. terminal 已提交后取消仍完成匹配 upsert/query，避免 MainActor/index 分裂。
8. 旧 actor query 忽略 cancellation 并迟到，也不能覆盖 AI-aware latest generation。
9. 新/旧 AI 文本、risk、recommendation、status、actionability 排序随文档替换立即更新。
10. text/filter/sort/reset 对 AI lookup/analyze、upsert/full build/document build 均为零增量。
11. initial build 失败时，AI 同步只走一次现有 detached full-build recovery，不做伪增量 fallback。
12. 旧 loading 阻塞于真实 backing mutation 前，cancel cached 先提交；释放旧调用后 actor 按同 ID
    revision 拒绝，cached/status 保持一致，拒绝调用不计 metrics/query。

Core 的四个新 actor 测试另覆盖：同 ID latest-wins；不同 ID 的并发合法更新都保留；full build 开始
立即作废旧 token；partial batch 只统计 accepted 文档，而全拒绝是严格 no-op。

## 精确 metrics 契约

- 初始 ready：`fullBuildCount = 1`、`batchUpsertCount = 0`、ViewModel
  `documentBuildCount = 1`。
- cached N：一次 batch，`batchUpsertCount +1`、`documentNormalizationCount +N`，full/document build
  均不变；3 项 fixture 最终 normalization 为 `3 + 3 = 6`。
- analyze/reanalyze：loading 1 + terminal 1，共 `batchUpsertCount +2`、normalization `+2`。
- batch analyze：loading 10 + terminal 10，共两次 actor call、normalization `+20`；测试含前置缓存 batch
  时总 `batchUpsertCount = 3`，但 full/document build 仍为 1。
- cancel：一次 batch，尺寸精确等于取消前 loading ID 数；非 loading 条目不进入 batch，空集合不调用
  upsert。
- failed initial build recovery：builder calls 为 2，最终 `fullBuildCount = 1`、
  `batchUpsertCount = 0`、ViewModel `documentBuildCount = 2`。
- conditional upsert：一次 actor call 中只要至少一个 document 被接受，`batchUpsertCount +1`，
  `documentNormalizationCount` 只增加 accepted document 数；空 batch、epoch/revision 全拒绝均严格
  metrics no-op，并返回 accepted count 0 阻止 ViewModel 提交 query。

## 并发设计

- 同一个 internal `ResultSearchIndexServing` existential 同时承担 versioned full publish、incremental
  upsert 与 query，测试和生产都不能注入不一致的 publisher/query index。
- 每次单项或批量文档构建前，ViewModel 先向该 actor 为目标 IDs 登记 token。per-ID revision 只会让
  同 ID 的旧工作过期，A 的新 revision 不会拒绝 B 已登记且仍合法的 token；normal batch 仍用一次
  `upsertIfCurrent` 原子发布。
- token 还绑定 actor 的 full-build epoch；新 generation 即使之后构建失败，也已经使此前 token 失效，
  成功 replace 后旧 incremental 同样不能覆盖新 snapshot。接受判定、engine mutation 与 metrics 记账
  在同一 actor 隔离域内线性化。
- batch detached task 只捕获 `[CleanableItem]` 与 assessment value snapshot；每 256 项检查 cancellation，
  完成后再次检查 parent cancellation、analysis generation 和 index readiness，才允许一次性发布。
- pre-network loading 同步携带 `analysisGeneration`，在等待 build、detached construction、actor upsert
  后都 fail closed；post-service guard 之前到达的 cancel 会阻止 terminal write/upsert。
- cancel 先完成 UI 回退和服务层取消，再开始任何 index wait/upsert；被阻塞的 incremental sync seam
  验证了该顺序。迟到服务响应受 post-service generation guard 拒绝。
- 进行中的 full build 由增量 helper 共享等待；完成后用最新 snapshot upsert，因此旧 full snapshot
  不能成为最终状态。显式 Task 2 versioned refresh、失败恢复及 superseded-build UI 门禁保持原实现。

## Fresh verification

- `ResultsSearchAIUpsertTests`：12 tests / 1 suite，PASS（真实 Xcode selector）。
- Task 2/3 与现有 App regressions：35 tests / 4 suites，PASS。
- 合并 App selectors：47 tests / 5 suites，PASS（真实 `xcodebuild`，提交前 fresh 运行）。
- `swift test --filter SearchDocumentFactoryTests`：3 tests / 1 suite，PASS。
- `swift test --filter ResultSearchIndexTests`：13 tests / 1 suite，PASS。
- `swift test --filter AIAnalysisCoordinatorTests`：13 tests / 1 suite，PASS。
- 合计 76 tests / 8 suites 全部通过。
- `swift build`：PASS；`git diff --check` 与 staged diff-check：提交前 fresh 运行。

未运行无筛选 tests；未访问真实 Home/Trash、删除、网络、shell、Keychain 或 API-key persistence。

## 范围与 handoff

- 未修改搜索权重、AI 请求/缓存策略、选择策略、初始 full-build 架构或持久化。
- 未实现 Task 5 benchmark/benchmark gate，未修改扫描、删除或 API-key storage。
- Round 1 修复提交主题为 `Core: version incremental search updates`。Git commit 无法在自身内容中记录最终
  自哈希；最终 SHA 与提交后 clean/dirty 状态在交接回复中给出。
