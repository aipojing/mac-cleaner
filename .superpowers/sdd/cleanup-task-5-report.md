# Cleanup Task 5 Report — 事实化 CLI、历史与 SwiftUI 汇总

## 结果

- `CleanCommand` 与 `InteractiveCommand` 统一从 `CleanupReport` 构造独立的
  preview expected、verified permanent actual、verified trash 与成功/失败计数；两处均不再读取
  deprecated `totalFreed`。
- dry-run 只显示“预计可处理”，永久删除只在 `actualFreed > 0` 时显示“实际释放”，
  trash 只在 `trashedSize > 0` 时显示“已移入废纸篓 …，清空废纸篓后才释放”；
  混合结果同时显示两类数值。
- 两种 CLI 共用纯展示规则，并逐项输出结构化失败中精确的
  `需要恢复: <recoveryPath>`，不对恢复路径执行任何操作。
- `CleanupHistoryStore` 的 record、module summary 与累计值只使用 actual freed；
  dry-run 即使收到不一致的 report 也强制写入 0 freed。既有 Codable 模型未改变，
  持久化兼容性保留。
- `CleanupSummary` 新增 `dryRun`，expected/actual/trash/count 全部来自成功的 report 事实，
  不再使用输入 batch 的扫描大小。SwiftUI dry-run 使用“预览完成 / 预计可处理”，
  real run 分列实际释放与废纸篓字节。
- Cleanup 与 AppUninstaller 的失败详情都保留精确 recovery path，并只提供
  Finder reveal。两处均没有自动恢复、移动、重命名或删除路径。
- `stagingFailed` 与 `recoveryRequired` 已加入穷尽式图标映射；卸载完成 sheet 区分
  应用本体与残留项的结构化失败，正常 trash 文案不声称已释放空间。
- Round 1 修复后，Cleanup 失败详情只限制最多 20 条普通失败，但始终合并并展示全部
  `recoveryPath != nil` 的失败；每个恢复行的 Finder action 使用同一精确路径。

## TDD RED → GREEN

### CLI 事实与文案

RED：先收紧 dry-run 集成断言并新增纯 presentation tests：

- `swift test --filter dryRunListsCandidatePaths` 确定性失败，因为旧输出仍为
  `预计可回收: 0 B`，缺少 `预计可处理:`。
- `swift test --filter CLICleanCommandTests` 确定性编译失败，缺少随后实现的
  `CleanupRunFacts` 与 `CleanupCLIPresentation`。

GREEN：新增小型 Core 纯事实/展示 seam，并让两种 CLI 都消费它。测试覆盖 dry-run、
permanent、trash、mixed、failure count 与 exact recovery path。

### History

RED：先加入一个不一致 dry-run report 的防御性测试；旧实现将 500 bytes 同时写入
record total 与 module freed，断言确定性失败。

GREEN：dry-run record/module freed 显式强制为 0；既有 trash 测试继续证明 trash
expected/item facts可保留但 freed/cumulative 均为 0。

### SwiftUI presentation

RED：先加入纯 `CleanupSummary`、安全失败 icon、结构化 uninstall recovery path 测试；
定向 App build 确定性失败于旧 `FailureReason` switch 未覆盖 `.stagingFailed` 与
`.recoveryRequired`。

GREEN：summary 改由 report facts 构造，图标映射穷尽；Cleanup/AppUninstaller UI
展示恢复路径和 Finder action。定向 App suite 全部通过。

### Review Round 1 — late recovery 不受普通详情上限截断

RED：先构造 20 条普通失败、随后一条带 exact recovery path 的失败，再追加一条普通
overflow。定向 App test 确定性编译失败：缺少 wished-for
`CleanupFailureDetailsPresentation`，证明旧 `prefix(20)` 没有可保留 late recovery 的
展示语义。同期给既有 dry-run mixed summary 直接补上 `!hasDiscrepancy` 断言。

GREEN：新增窄 presentation seam，按原顺序保留最多 20 条普通失败，同时无上限保留
所有带 recovery path 的失败；row 的 `finderRevealPath` 直接来自该 exact path。View
消费该集合并仅对隐藏的普通失败显示剩余计数。回归测试断言 21 个可见详情、1 个隐藏
普通失败，以及 late recovery 的展示路径/Finder 路径均精确不变。

## 最终验证

- `swift test --filter CLIClean`：12 tests / 2 suites，PASS。
- `swift test --filter CleanupHistoryTests`：8 tests / 1 suite，PASS。
- `xcodebuild test -project MacCleaner.xcodeproj -scheme MacCleanerApp -destination 'platform=macOS' -only-testing:MacCleanerAppTests/AppUninstallerSelectionTests CODE_SIGNING_ALLOWED=NO`：8 tests / 1 suite，PASS。
- `swift build`：PASS。
- `xcodebuild build -project MacCleaner.xcodeproj -scheme MacCleanerApp -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO`：PASS。
- changed CLI grep：`totalFreed`、`预计可回收`、`已回收` 均无匹配。
- `git diff --check`：PASS。

## 额外文件与安全边界

新增 `Sources/MacCleanerCore/Models/CleanupRunFacts.swift`，原因是 SwiftPM tests 不导入
CLI executable target；该文件只承载 report 聚合与纯文本行生成，不包含命令入口或
文件系统副作用。新增的 App tests 是纯 summary/presentation seam。

本 Task 未运行无筛选 `swift test`，未调用真实 Trash，未对真实 home、
`/Applications`、`/Library` 或 `~/.Trash` 做 non-dry-run 操作。未修改删除执行、
allow roots、扫描、simulator、API key/Keychain，也未扩大此前排除的 module failure UX。
