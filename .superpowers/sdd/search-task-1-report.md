# Search Task 1 Report — Incremental in-memory ResultSearchIndex

## 结果

- 新增 public `ResultSearchIndex` actor，状态仅存在当前进程 session 内；不访问持久化、文件
  系统、AI 或网络。
- actor 持有稳定 `orderedIDs`、`documentsByID` 与单一 `ResultSearchEngine` snapshot。
- `replaceAll` 由 ID 首次出现决定位置、末次出现决定内容；每次调用执行一次 full build。
- 非空 `upsert` 将现有 ID 原位更新，新 ID 按输入首次出现顺序追加，同批重复 ID 使用末次
  内容；每次调用只执行一次 batch rebuild。空 `upsert([])` 明确定义为严格 no-op，不改变
  snapshot 或 metrics。
- `remove` 只在至少一个现存 ID 被移除时重建，survivor 相对顺序保持；空集或全未知集合为
  严格 no-op。
- `searchIDs` 只递增 query count 并执行 `engine.search(query).map(\.id)`，不会重建文档、
  ID 数组、dictionary 或 engine。
- `SearchDocument.replacingAssessment(state:)` 保留 ID、basename、path、tags、bundle、module、
  size 及其已有规范化事实，只根据 `state.assessment` 重建 AI text/risk/recommendation/
  confidence，并用 `AssessmentStatus(state)` 更新状态。loading/failed 的 `previous` 继续提供原
  assessment 事实。
- 未修改 `ResultSearchEngine` 的字段权重、normalizer、筛选或 deterministic tie-break。

## TDD RED

先新增 `ResultSearchIndexTests` 并扩展 direct-engine parity 测试，再运行：

```text
swift test --filter ResultSearchIndexTests
```

确定性编译失败：`cannot find 'ResultSearchIndex' in scope`，同时
`SearchDocument` 缺少 `replacingAssessment`。失败来自待实现 API，而非测试 fixture 或环境。

## GREEN 与测试契约

`ResultSearchIndexTests` 共 7 tests / 1 suite，覆盖：

1. replaceAll 首位置/末内容去重和 full-build/document metrics；
2. upsert 原位更新、首次追加顺序、末内容和单 batch metrics；
3. 空 upsert 的 snapshot/metrics no-op；
4. remove survivor 顺序与未知/空集合 no-op；
5. 1,000 文档上连续查询不改变 build/normalization metrics，只累计 query；
6. task group 并发执行 60 query + 60 upsert + 60 remove，无 sleep/timing 假设，所有查询
   snapshot 及最终 IDs 均 duplicate-free；
7. assessment 固定事实、规范化事实、loading/failed previous 与空 assessment 语义。

`ResultSearchEngineTests` 从 8 增至 9 tests / 1 suite。新增 parity seam 在 replace + upsert +
remove 后，将索引与同一 ordered document snapshot 的直接 engine 对比，覆盖 relevance、
actionability、size、module、risk、recommendation、assessment status、minimum size、空文本和
组合筛选；每次结果均完全相等且无重复 ID。

## Metrics 语义

- `fullBuildCount`：每次 `replaceAll` 增加 1，包括替换为空 snapshot。
- `batchUpsertCount`：每次非空 `upsert` 增加 1；空 batch 不增加。
- `documentNormalizationCount`：累计传入 replace/non-empty upsert 的文档数量，包含输入中的
  重复 ID；`SearchDocument` 在进入 actor 前已规范化，因此该指标表示提供给索引更新的文档
  工作量，不声称查询重新规范化。
- `queryCount`：每次 `searchIDs` 增加 1，包括空文本查询。
- remove 不伪装成 full build 或 batch upsert；它仅在状态实际变化时重建 snapshot。

## Fresh verification

- `swift test --filter ResultSearchIndexTests`：7 tests / 1 suite，PASS。
- `swift test --filter ResultSearchEngineTests`：9 tests / 1 suite，PASS。
- `swift build`：PASS。
- `git diff --check` 与 staged diff-check：PASS。

按 brief 未运行无筛选测试。

## 范围

未接入 UI/ViewModel（Tasks 2–4），未新增持久化、文件系统或 AI/network 调用，未修改搜索
权重，也未触碰扫描、删除、API Key/Keychain 或 module failure UX。
