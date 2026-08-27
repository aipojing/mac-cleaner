# Search Task 5 Report — Production ResultSearchIndex benchmark

## 结果

- Release `search` suite 不再直接构造 `ResultSearchEngine`。它在同一个生产 `ResultSearchIndex` actor
  上执行完整会话生命周期：固定 seed 42 构建 10,000 个规范化文档、登记 full-build generation、
  一次 full replace、为固定 1,000 个 IDs 登记 per-ID revision token、一次 conditional batch upsert、
  5 轮预热，以及两轮相同的 20 个 actor queries。
- `build_ms` 覆盖合成 `SearchDocument` 创建到 versioned replace 完成；`batch_upsert_ms` 覆盖 token
  登记、1,000 个更新文档创建和一次 `upsertIfCurrent`。两者只作为硬件相关观测值。
- 两轮 query 精确比较每个 query 的 ID 顺序；只计时第二轮并报告 p50/p95。query 前后 actor metrics
  证明规范化增量为 0，且恰有 40 次 measured query calls。
- exit 0 的结构门槛同时要求：10,000 文档、20 queries、full build 1、batch upsert 1、1,000 个更新
  全部 accepted、总 normalization 11,000、query normalization 0、两轮顺序稳定，以及 p95 <= 100 ms。
  空、缺 token、重复 full/upsert 或 rejected documents 均无法被 JSON 隐藏。
- README 明确该基准是 session-memory-only 合成 workload，不访问文件系统/网络/AI，不建立持久目录
  索引；100 ms 是产品交互响应门槛，不代表与 CleanMyMac 或其他产品做过实机性能对等测试。

## Changed files

- `Benchmarks/MacCleanerBenchmarks/main.swift`
- `Tests/MacCleanerTests/Services/ResultSearchPerformanceContractTests.swift`
- `README.md`
- `.superpowers/sdd/search-task-5-report.md`

## TDD RED → GREEN

先新增 Core performance contract：使用 10,000 个确定性 value-only `SearchDocument`，通过真实 actor
执行 versioned full build、1,000-document versioned incremental batch、5 轮预热和两轮 20 queries。
它直接断言 accepted IDs/count、stable order、full/batch/normalization/query metrics，不包含 wall-clock
阈值，也没有 filesystem/network/AI dependency。Task 4 actor 已具备该结构，因此此 Core contract 首次
运行即 PASS（1 test / 1 suite，Debug 约 5.94 秒）；Task 5 的缺口位于 benchmark harness/output。

在修改 benchmark 前运行 Release search 并用预先写好的 `jq -e` schema gate 检查全部必需字段，得到
确定性 RED：旧 direct-engine JSON 使 gate 输出 `false` 并以非零状态退出，缺少 `suite`、`build_ms`、
`batch_upsert_ms`、`full_builds`、`batch_upserts`、`accepted_upsert_documents` 和
`normalizations_during_queries`。

最小 GREEN 将 search suite 改为 async actor lifecycle，并让 JSON 与退出状态共用同一组真实 metrics
和 structural gates。Core contract 随后仍 PASS（1 test / 1 suite，Debug 约 6.10 秒）。

## Fresh Release JSON

最终 search run 1：

```json
{"suite":"search","documents":10000,"queries":20,"build_ms":67.758,"batch_upsert_ms":10.630,"p50_ms":20.637,"p95_ms":47.821,"stable_order":true,"full_builds":1,"batch_upserts":1,"accepted_upsert_documents":1000,"normalizations_during_queries":0,"total_document_normalizations":11000,"query_calls_during_measured_rounds":40}
```

最终 search run 2：

```json
{"suite":"search","documents":10000,"queries":20,"build_ms":67.190,"batch_upsert_ms":11.535,"p50_ms":19.222,"p95_ms":28.355,"stable_order":true,"full_builds":1,"batch_upserts":1,"accepted_upsert_documents":1000,"normalizations_during_queries":0,"total_document_normalizations":11000,"query_calls_during_measured_rounds":40}
```

Traversal regression：

```json
{"suite":"traversal","legacy_fts_entries":16,"shared_fts_entries":2,"entry_reduction":0.875,"peak_concurrency":2,"stable_sizes":true}
```

Applications regression：

```json
{"suite":"applications","apps":200,"residual_entries":5000,"first_app_ms":30.139,"complete_ms":365.417,"switch_p95_ms":0.001,"root_enumerations":14,"launch_plist_reads":250,"fts_entries":37,"stable_results":true}
```

两次 search 均 exit 0；p95 分别为 47.821 ms 与 28.355 ms，低于 100 ms，全部结构与 metrics 门槛
一致。Traversal/applications 均 exit 0；它们只使用既有隔离临时 fixture。

## Core 与构建验证

- `swift test --filter ResultSearchPerformanceContractTests`：1 test / 1 suite，PASS。
- `swift test --filter ResultSearchIndexTests`：13 tests / 1 suite，PASS。
- `swift test --filter ResultSearchEngineTests`：9 tests / 1 suite，PASS。
- `swift build`：提交前 fresh 运行。
- `git diff --check` 与 staged diff-check：提交前 fresh 运行。

未运行无筛选 tests；未访问真实 Home、Applications、Library 或 Trash，未执行删除、网络、shell
subprocess、Keychain 或 API-key 操作。

## Residual caveats 与 handoff

- 数据集是固定 seed 的内部合成文档，不代表真实用户目录分布，也不用于产品间性能对比。
- p50/p95、`build_ms`、`batch_upsert_ms` 会受硬件与系统负载影响；只有 p95 100 ms 与结构不变量是
  hard gates。
- benchmark 索引仅存在于进程会话内，不验证持久化索引、文件系统扫描或网络 AI latency。
- 提交主题为 `Benchmarks: measure result search build and updates`；最终 SHA 与提交后工作树状态在交接
  回复中提供。
