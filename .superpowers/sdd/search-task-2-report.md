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
- assessment 驱动的中间阶段 full refresh 同样使用 detached 文档构建。旧构建会被取消，并由
  build generation 在 actor replace 前后检查，不能把旧 assessment snapshot 发布为 ready。

## Changed files

- `Sources/MacCleanerCore/Services/SearchDocumentFactory.swift`
- `Sources/MacCleanerApp/Features/Results/ResultsViewModel.swift`
- `Tests/MacCleanerTests/Services/SearchDocumentFactoryTests.swift`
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

## 并发设计

- `ResultsViewModel` 只在 MainActor 捕获 immutable、`Sendable` 的 item 数组、assessment dictionary、
  builder 和 index actor reference；文档 normalization 在 user-initiated detached task 中执行。
- 默认 builder 每 256 项及返回前检查 cancellation，测试 builder 用 actor + continuation 提供无
  sleep 的确定性 gate。
- 每次 build 递增 generation 并取消上一个 task；只有 generation 仍为最新的结果才允许调用
  `replaceAll`，replace 返回后再次核对 generation 才能标记 ready 并发布 query 结果。
- 查询只从 actor 获取 ID，再用初始化时的 immutable lookup 做 O(匹配数) 映射；搜索、筛选、
  排序不访问 AI，也不修改 selection。

## Fresh verification

- `swift test --filter SearchDocumentFactoryTests`：3 tests / 1 suite，PASS。
- `swift test --filter ResultSearchIndexTests`：7 tests / 1 suite，PASS。
- App 定向 `xcodebuild`（responsiveness + existing search + existing AI）：
  20 tests / 3 suites，PASS；其中新增 suite 为 6 tests，既有 suites 为 14 tests。
- `swift build`：PASS。
- `git diff --check` 与 staged diff-check：提交前执行，见最终验证记录。

没有运行无筛选测试，没有访问真实 Home/Trash、网络、shell 或 Keychain。

## 范围与剩余边界

- 未实现 Task 3 的完整 query generation/debounce commit protocol；本次只保留 150 ms debounce，
  并加入 build generation 所需的最小 stale-build 防护。
- 未实现 Task 4 的 assessment incremental upsert；assessment 改变仍触发 detached full refresh。
- 未接持久化、文件系统或 AI 到搜索管线，未修改搜索权重、删除、扫描或 API-key 存储。
- 实现提交主题为 `App: build result search documents off the main actor`。Git commit 不能在自身
  内容中记录最终自哈希；最终解析出的 SHA 与提交后 clean/dirty 状态记录在交接回复中。
