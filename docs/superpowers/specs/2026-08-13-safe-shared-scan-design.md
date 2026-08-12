# 安全选择与共享单遍扫描设计

**日期：** 2026-08-13

**状态：** 已确认设计，待实施计划

**范围：** 标准扫描的安全边界、确定性性能基线与会话级共享目录快照

## 目标

本阶段解决三个彼此依赖的问题：

1. 防止 Homebrew Cellar 安装目录被当成普通缓存候选直接删除。
2. 让“全选”只包含本地规则能够确定为可自动选择的项目，并让产品文案区分“发现占用”与“可安全释放”。
3. 将标准扫描中重叠目录的多次完整 FTS 遍历合并为一次会话级遍历，在合成目录基准中保持结果完全一致，并将访问条目数至少减少 50%。

本阶段不引入跨启动持久索引、FSEvents、完整扫描界面改版，也不重写大文件与重复文件的专用扫描算法。

## 现状与问题

`DiskScanner.directorySize(at:)` 每次调用都会独立执行完整 FTS 遍历。标准模块中有大量目录大小调用，且 `~/Library/Caches`、Gradle 缓存和日志目录等范围存在父子或跨模块重叠。结果合并发生在扫描之后，无法回收已经发生的重复元数据读取。

安全方面，`DeveloperCachesModule` 目前按版本字符串排序，把 Homebrew Cellar 中非最新目录当成缓存候选；这绕过了 Homebrew 自身的依赖、pin、版本安装状态和清理决策。结果页的全选规则只检查文件身份与符号链接类型，也无法区分可再生缓存和需要人工判断的 SDK、运行时、归档或日志。

## 方案选择

采用“共享快照渐进迁移”方案：

- 不只缓存完全相同的路径，因为这不能消除父子目录重叠。
- 不一次性改写所有模块为统一规则引擎，因为回归面过大。
- 在 `ScanContext` 中增加会话级 `TraversalSnapshotStore`，由模块声明目录统计根；`ScanCoordinator` 规划互不重叠的根，并让已迁移模块从共享快照查询目录大小。未迁移调用仍可使用现有 `DiskScanner`。

该方案优先降低标准扫描的主要重复工作，同时保留逐模块迁移与回退能力。

## 安全模型

### 选择资格

新增公开、可发送的枚举 `CleanupSelectionEligibility`：

```swift
public enum CleanupSelectionEligibility: Sendable {
    case safeToAutoSelect
    case reviewRequired
}
```

`CleanableItem` 新增 `selectionEligibility` 字段，事实初始化器默认值为 `.reviewRequired`。安全结论不写入 `evidenceTags`，因为标签继续只承载“对象是什么”的事实。

只有满足以下条件的模块候选可以显式使用 `.safeToAutoSelect`：

- 路径属于模块静态声明的缓存或可重建构建产物根；
- 删除后不会移除唯一用户内容、已安装运行时、SDK、模拟器、归档或诊断记录；
- 删除不依赖 AI 结论、文件名推测或版本字符串排序；
- 删除策略目录允许该路径，执行阶段仍会通过身份与路径护栏。

第一批自动安全范围：

- 应用缓存模块明确枚举出的 `~/Library/Caches` 子目录；
- Gradle、Maven、npm、Yarn、pnpm、CocoaPods、Pub、Cargo、Go、pip、SwiftPM 的下载或构建缓存；
- `~/Library/Caches/Homebrew`；
- Xcode DerivedData 与 CoreSimulator Caches；
- Android/Gradle 的缓存目录；
- AI 工具中名称和静态根都明确为缓存的项目；
- Docker 应用缓存与 buildx 缓存，不包括虚拟磁盘或用户镜像数据。

以下项目保持 `.reviewRequired`：模拟器、SDK、运行时、Xcode Archives、DeviceSupport、日志、Docker 数据盘，以及任何语义不确定或未显式分类的候选。

### 合并与选择规则

`CandidateMerger` 合并重复候选时采用保守规则：只要任一来源为 `.reviewRequired`，合并结果就是 `.reviewRequired`。

模块全选和全局“全选安全项”都必须同时满足：

1. `selectionEligibility == .safeToAutoSelect`；
2. 存在扫描时记录的 `fileIdentity`；
3. 文件对象不是符号链接。

人工审阅项仍允许用户逐项选择，最终执行继续由现有删除策略、身份校验和内容漂移规则裁决。AI 不能改变选择资格。

### Homebrew 边界

`DeveloperCachesModule` 停止枚举 `/usr/local/Cellar` 和 `/opt/homebrew/Cellar`。`DeletionPolicyCatalog` 同步移除这两个允许根。标准扫描只保留 `~/Library/Caches/Homebrew` 候选。

本阶段不调用 `brew cleanup`，避免扫描阶段依赖外部命令状态；若未来加入 Homebrew 专项清理，应以 `brew cleanup -n` 的预览为候选事实，并由 `brew cleanup` 执行，而不是直接删除 Cellar。

### 产品文案

- 扫描摘要的候选总量使用“发现占用空间”，不再称为“可清理空间”。
- “全选可清理项”改为“全选安全项”。
- 结果列表对 `.reviewRequired` 显示“需审阅”，对 `.safeToAutoSelect` 显示“可安全选择”。
- 本阶段不调整整体布局、颜色系统或导航结构。

## 扫描架构

### 模块根目录声明

`CleanerModule` 增加默认返回空数组的 `directorySizeRoots` 属性。需要共享快照的标准模块返回其目录大小统计所覆盖的根目录。根必须是模块原本就会遍历的范围，不能为了减少 FTS 次数扩大到无关父目录。

动态候选通过声明稳定的上级根解决，例如应用缓存声明 `~/Library/Caches`，Android SDK 模块声明每个实际 SDK 根。运行时不存在的根会被忽略。

### 根目录规划

`ScanCoordinator` 收集所选模块的声明根并执行以下规范化：

1. 标准化路径，去除尾部斜杠和重复项；
2. 按路径层级从浅到深排序；
3. 仅当已有根是候选根的真实路径祖先时移除后者；
4. 不因共同前缀而合并兄弟目录；
5. 不跨文件系统设备扩展根目录。

例如，`~/Library/Caches` 会覆盖其中的 Homebrew、pip 和 Docker 缓存声明；Xcode DerivedData 与 Archives 仍是两个独立根，不会被扩大成整个 `~/Library/Developer`。

### TraversalSnapshot

每个规划根产生一个不可变 `TraversalSnapshot`，至少包含：

```swift
public struct TraversalSnapshot: Sendable {
    public let root: String
    public let allocatedBytesByPath: [String: Int64]
    public let visitedEntryCount: Int
}
```

构建器使用一次 `fts_open`：

- 使用 `FTS_PHYSICAL | FTS_NOCHDIR`，不跟随符号链接；
- 在 `FTS_D` 时压入目录帧，在 `FTS_DP` 时把大小向父帧传播；
- 文件大小使用 `max(0, st_blocks) * 512`；
- 同一根内按 device/inode 对硬链接只计一次；
- 每轮读取检查任务取消；
- 不可读分支被跳过并记录诊断，不让单个分支终止整个快照；
- 继续通过 `FTSTraversalGate` 控制全进程并发。

### TraversalSnapshotStore

`TraversalSnapshotStore` 是一次扫描共享的 actor。它接收规划根，并为每个根保存正在进行或已完成的快照任务。并发查询同一根时复用同一个任务，避免缓存击穿。

`ScanContext.directorySize(at:)` 的行为：

1. 找到包含目标路径的最具体规划根；
2. 获取或等待该根快照；
3. 返回快照中目标路径的物理占用；
4. 若没有规划根，则调用现有 `DiskScanner.directorySizeAsync(at:)`；
5. 若整个根快照无法创建，则针对目标路径回退到现有单目录扫描；
6. 若只是子分支不可读，返回可读部分的统计并保留诊断。

Store 暴露只读指标快照：规划根数、实际 FTS 次数、访问条目数、回退次数和总遍历耗时。指标用于 benchmark、日志和诊断，不参与业务判断。

### 模块迁移

第一阶段迁移标准扫描中使用 `directorySize` 的模块：

- `ApplicationCachesModule`
- `DeveloperCachesModule`
- `XcodeModule`
- `AndroidSDKModule`
- `SystemLogsModule`
- `IOSSimulatorsModule`
- `AIToolCachesModule`
- `DockerModule`

模块的同步辅助函数改为异步，并通过 `ScanContext.directorySize(at:)` 查询。候选路径、显示名称、物理大小语义和现有过滤规则保持不变，Homebrew Cellar 移除和选择资格字段除外。

`LargeFileScannerModule` 与 `DuplicateFilesModule` 保持现有单遍/分阶段算法，不接入目录大小快照。

## 错误与取消

- 扫描开始前取消：不创建快照任务。
- 等待共享快照时取消：向调用方抛出 `CancellationError`，Store 不把取消结果缓存成成功值。
- 根目录不存在：视为大小 0，不计为失败回退。
- 根级 `fts_open` 失败：记录一次失败并对具体查询使用旧扫描器回退。
- 局部分支权限不足：跳过分支、保留已读取结果，并增加诊断计数。
- 一个模块失败不取消其他模块；整体任务取消仍沿用 `ScanCoordinator` 的传播语义。

## 性能基线

扩展 `MacCleanerBenchmarks`，保留现有 10,000 文档搜索基准，并新增确定性目录扫描场景。合成树包含：

- 一个父缓存根；
- 多个模块重复请求的子目录；
- 至少三级嵌套目录；
- 普通文件、空目录、硬链接和符号链接；
- 固定文件大小与固定查询顺序。

旧路径使用可返回 `visitedEntryCount` 的 `DiskScanner` 测量接口逐目录扫描；新路径通过同一个 `TraversalSnapshotStore` 查询相同目录。输出至少包括：

```json
{
  "legacy_traversals": 0,
  "snapshot_traversals": 0,
  "legacy_entries": 0,
  "snapshot_entries": 0,
  "entry_reduction_ratio": 0.0,
  "sizes_equal": true
}
```

Release benchmark 的硬门槛：

- 所有查询大小与旧算法完全相等；
- `entry_reduction_ratio >= 0.50`；
- 新算法实际 FTS 次数不超过规划后的互不重叠根数量；
- 保留现有搜索 p95 与稳定排序门槛。

真实用户目录的标准扫描记录总耗时、模块耗时和遍历指标，但不设置机器相关的绝对秒数门槛。

## 测试策略

所有行为变更使用 Swift Testing 按红—绿—重构实施。

### 核心单元测试

- 根规划：重复根、父子根、相似字符串前缀、兄弟根和标准化路径。
- 快照大小：父目录、子目录、空目录、物理占用、硬链接和符号链接。
- Store：并发请求只构建一次、未规划路径回退、根失败回退和取消传播。
- 合并：选择资格使用保守规则，其他候选事实保持稳定。
- 选择策略：默认不选、全选排除人工审阅项、符号链接和无身份项。

### 模块回归测试

- Homebrew Cellar 即使存在多个版本也不产生候选。
- Homebrew 下载缓存仍产生自动安全候选。
- 每个迁移模块在合成根上与迁移前的候选路径和大小一致。
- 真实用户主目录不得作为测试 fixture；现有相关测试改用临时目录和依赖注入。

### UI/ViewModel 测试

- 摘要文案使用“发现占用空间”。
- 全选按钮使用“全选安全项”。
- 人工审阅项不会被模块全选或全局全选，但可逐项选择。

### 完整验证

依次运行：

1. 与改动相关的 Swift Testing filters；
2. `swift test`；
3. `swift run -c release MacCleanerBenchmarks`；
4. `xcodebuild test -project MacCleaner.xcodeproj -scheme MacCleanerApp -destination 'platform=macOS'`；
5. Debug App 的标准扫描，记录总耗时和快照指标，不执行清理。

## 兼容性与迁移

- 新字段提供保守默认值，已有构造点在未迁移时仍可编译并默认要求人工审阅。
- `CleanerModule.directorySizeRoots` 提供默认空实现，专项模块与测试模块无需立即修改。
- `DiskScanner.directorySize` 保留，作为未规划路径和快照失败的兼容回退。
- CLI JSON 增加选择资格属于输出结构变化；字段名固定为 `selectionEligibility`，值为 `safe_to_auto_select` 或 `review_required`。
- 不改变删除报告结构、AI 评估协议或持久缓存格式。

## 完成标准

- Homebrew Cellar 不再出现在扫描候选或开发缓存删除允许根中。
- 全局和模块全选不会包含任何人工审阅项。
- 标准扫描所有目录大小调用通过共享上下文，专项扫描保持原算法。
- 合成基准中新旧大小完全一致，访问条目数至少降低 50%。
- 所有确定性测试、Release benchmark 和 Xcode 测试完成并通过；若仓库已有失败，必须单独记录并证明与本改动无关。
