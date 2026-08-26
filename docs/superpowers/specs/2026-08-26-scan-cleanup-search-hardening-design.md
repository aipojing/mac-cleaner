# 扫描、清理语义与结果搜索加固设计

**日期：** 2026-08-26

**状态：** 待最终复核

**范围：** 技术审查问题 2、3、4、6、7，以及普通应用缓存与卸载残留扫描基线

## 决策摘要

本阶段采用一次可验证的“稳健重构”，同时解决以下问题：

1. 把阻塞式 FTS 遍历移出 Swift 协作线程池，并让全进程最多只有两个遍历任务实际运行。
2. 在一次标准扫描中规划互不重叠的根目录，构建会话级目录快照，父子目录不再重复完整遍历。
3. 清理报告严格区分预计大小、永久删除后实际释放大小和移入废纸篓大小；试运行不再伪造实际释放量。
4. 删除目标先在已打开的父目录中原子隔离并重新核对身份，再执行永久删除或移入废纸篓，避免原路径被替换后误删其他对象。
5. 结果页缓存搜索文档，在非主线程执行查询，只把最终 ID 映射结果提交给主线程。
6. 建立普通应用目录与残留发现索引：应用缓存优先按真实 bundle 信息归属，卸载残留目录只枚举一次；开发者分类建立在这套基础索引之上。

本轮明确不处理：

- API Key 存储方式；继续保持现有 UserDefaults 行为。
- 模块失败仍被整体扫描界面当作完成的问题。
- SQLite、FSEvents 或跨启动持久化索引。
- Homebrew 规则、现有删除允许根之外的新清理范围或整体视觉界面改版。
- 大文件与重复文件模块自身的搜索算法改写。

## 方案比较

### 方案 A：局部参数调优

只降低模块并发数、增加 debounce，并在合并结果时去重。改动最少，但父子目录仍然在合并前重复读取，阻塞 FTS 仍占用协作线程，删除竞态和报告语义也没有得到结构性修复。

### 方案 B：会话快照与原子隔离（采用）

增加普通应用目录索引、专用阻塞 IO 执行器、会话级遍历快照、明确的报告语义、原子隔离删除执行器和后台搜索索引。它不持久化用户文件目录，兼容当前模块边界，能够用合成目录和临时文件做确定性验证。

### 方案 C：持久化增量索引

使用 SQLite 保存目录元数据，并由 FSEvents 增量维护。长期扫描速度上限更高，但需要处理事件丢失、卷重挂载、数据库迁移、隐私生命周期和全量重建；当前没有基线数据证明需要承担这些复杂度，因此留作后续独立项目。

## 零、普通应用能力是扫描基线

开发者缓存是产品差异化能力，但不能成为扫描架构的中心。新的依赖关系固定为：

```text
普通应用目录 + 通用文件遍历/大小快照
                  ↓
       应用缓存与卸载残留扫描
                  ↓
      开发者工具识别与专项清理规则
```

即使用户没有启用任何开发者模块，应用缓存和卸载器也必须得到完整、准确且有界的扫描结果；启用开发者模块后，只增加更精细的语义分类和专项候选，不重新遍历普通应用扫描已经覆盖的目录。

### 应用目录索引

新增会话级 `ApplicationCatalogStore`，产生不可变 `InstalledApplicationCatalog`。它是应用缓存和卸载器共同依赖的事实来源，不包含删除建议：

- 扫描 `/Applications` 与 `~/Applications` 的直接 `.app`，并支持普通第三方分类目录中的一层嵌套 `.app`；遇到 `.app` 后不继续向 bundle 内枚举其他 app；
- 不把 `/System/Applications` 和其他系统保护目录纳入可卸载应用；
- 解析本地化显示名、bundle ID、版本、图标、规范化路径与扫描身份；
- 同一 bundle ID 的多个真实安装路径分别保留，路径去重后稳定排序；
- 应用 bundle 大小由共享遍历快照一次计算，不再为每个 app 单独递归扫描；
- 构建 bundle ID、显示名、可执行名和厂商/产品组件的只读反向索引，供缓存归属和残留匹配复用。

目录根与 home 必须可注入。单元测试不访问真实 `/Applications` 或用户主目录。

### 普通应用缓存

`ApplicationCachesModule` 仍以 `~/Library/Caches` 为安全边界并继续使用废纸篓，但不再以硬编码 `knownApps` 作为主要识别方式：

1. 先用应用目录索引做 bundle ID 精确匹配；
2. 再匹配经过边界约束的厂商/产品两层目录；
3. 静态别名表只作为显示名回退，不参与安全结论；
4. 无法归属的缓存仍作为“未知应用缓存”展示，不静默丢弃；
5. Apple/system-managed 缓存单独标记来源，不与普通第三方缓存混为一类；
6. 开发者工具缓存先作为普通缓存被发现；启用开发者模块时由候选合并保留开发者来源和更具体标签，不重复统计空间。

移除固定“只返回前 30 项”的截断。扫描层保留全部达到可配置展示阈值的候选，并同时记录阈值以下条目的数量与总大小；默认阈值作为产品配置集中管理，不再写死在模块内部。排序、筛选和列表虚拟化由结果页承担，不能通过静默截断伪造扫描完整性。

### 卸载残留发现索引

当前卸载器会为每个 app 重复枚举 Preferences、LaunchAgents、Group Containers 和 Crash Reports，并为每个残留目录单独同步遍历。新增会话级 `ResidualDiscoveryIndex`：

- Preferences、LaunchAgents/Daemons、Saved Application State、Containers、Group Containers、Application Scripts、HTTPStorages、WebKit 和 DiagnosticReports 的目录项每个会话只枚举一次；
- LaunchAgent/Daemon plist 每个文件最多解析一次，索引 Label、Program 与 ProgramArguments；
- Application Support、Caches 和 Logs 的一级厂商/产品名称只建立浅层名字索引，不在页面打开时盲目递归整个用户数据目录；
- 查询某个 app 时，先从索引得到去重后的候选路径，再通过共享快照按最小非重叠根计算大小；同一路径后续查询直接复用；
- 已选择的 app 和当前可见 app 优先，后台预取保持最多两个并发并响应页面取消；
- 切换 app 时继续用 generation/身份检查拒绝过期结果覆盖当前选择。

残留匹配结果新增事实字段 `ResidualOwnership`：

- `exclusive`：bundle ID 精确路径、精确边界 preference/container 或程序路径位于 app bundle 内；
- `shared`：Group Container 或能够被多个已安装 app 关联的路径；
- `heuristic`：仅由显示名、厂商/产品名称推导；
- `unknown`：无法建立可靠归属。

批量选择只能包含 `exclusive` 且身份可验证的残留。`shared`、`heuristic` 和 `unknown` 必须显示归属依据并由用户逐项确认；任何一个残留路径关联多个已安装 app 时采用更保守的 `shared`。这项规则只影响卸载残留，不引入全局自动清理资格改造。

应用本体和已选择残留最终都使用本设计的 `SecureDeletionExecutor` 移入废纸篓，统一获得身份复核、原子隔离、失败回滚和诚实的“移入废纸篓”数值语义。

## 一、阻塞 IO 执行模型

### 问题

当前 `FTSTraversalGate.withPermit` 只让等待许可的任务挂起，拿到许可后的同步 `fts_read` 循环仍在 Swift 协作线程上运行。部分模块又在 async 调用链中使用同步 `directorySizesBatch`，后者通过 `DispatchQueue.concurrentPerform` 为每个路径创建工作并在全局 gate 上阻塞。大量真实目录或测试并行运行时，会形成很多等待线程和长时间占用的协作线程。

### 新执行器

新增进程级 `FileTraversalExecutor`，职责只有调度阻塞文件遍历：

- 执行宽度固定为 2，与现有 FTS 上限一致；
- 待执行工作保存在队列中，未获槽位的任务不占用线程；
- 真正的 FTS 循环由专用 utility GCD 队列执行，不进入 Swift 协作线程池；
- 等待中的任务取消后立即从队列移除并抛出 `CancellationError`；
- 已开始的任务通过线程安全取消令牌在每次 `fts_read` 后停止；
- 完成、失败和取消都只恢复 continuation 一次并归还槽位；
- 暴露当前数、峰值、排队数和已启动遍历数，只用于测试、基准和诊断。

`FTSTraversalGate.withPermit` 改为这个执行器的兼容门面，所有 async FTS 入口自动获得专用线程语义。遗留同步 API 保留，但 `directorySizesBatch` 只启动最多两个固定 worker，不再按路径数创建等待线程。标准扫描模块全部改用 async 查询后，同步批处理只用于兼容和少量同步调用点。

## 二、会话级共享遍历快照

### 根目录声明与规划

`CleanerModule` 增加默认空实现的 `directorySizeRoots`。标准模块声明自己原本就会统计的稳定根目录；不能为了减少遍历而扩大到无关父目录。

`TraversalRootPlanner` 对所选模块的根执行：

1. 标准化路径并去重；
2. 按路径组件深度排序；
3. 只在已有根是候选根的真实祖先时移除后者；
4. 不合并兄弟目录或仅字符串前缀相同的目录；
5. 不跨文件系统设备扩展根。

例如 `~/Library/Caches` 覆盖其中的 Yarn、Homebrew 和 Docker 缓存声明，但 DerivedData 与 Archives 保持两个独立根。

### 快照结构

每个规划根只执行一次 `fts_open`，自底向上生成不可变 `TraversalSnapshot`：

```swift
public struct TraversalSnapshot: Sendable {
    public let root: String
    public let allocatedBytesByPath: [String: Int64]
    public let visitedEntryCount: Int
    public let unreadableEntryCount: Int
}
```

统计规则保持现状：`FTS_PHYSICAL | FTS_NOCHDIR`、不跟随符号链接、使用 `st_blocks * 512`、同一 device/inode 的硬链接在一个根内只计一次。目录在 `FTS_DP` 阶段把累计值写入字典并向父目录传播。

### Store 与模块查询

一次 `ScanCoordinator.scan()` 创建一个 `TraversalSnapshotStore` actor，并注入 `ScanContext`。Store 按规划根保存正在进行或完成的构建任务：

- 同一根的并发请求复用一个构建任务，避免缓存击穿；
- 查询选择包含目标路径的最具体规划根；
- 未规划路径通过专用 IO 执行器做单目录回退；
- 根不存在返回 0；根级打开失败记录诊断并回退；
- 局部分支不可读时保留可读结果和错误计数；
- 取消调用方时不把取消结果缓存成成功快照。

迁移顺序以普通应用为先：`ApplicationCatalogStore`、应用缓存和卸载残留率先接入，再迁移开发缓存、Xcode、Android SDK、系统日志、iOS 模拟器、AI 工具缓存和 Docker。`AppUninstallerService` 的应用 bundle 与残留大小统计全部改用 async 共享快照，避免从 async 调用链回到同步批处理。大文件、重复文件和磁盘树保留各自的单遍算法，但它们的阻塞 FTS 同样由专用执行器承载。

跨模块候选仍由 `CandidateMerger` 在扫描后合并；共享快照只消除 IO 重复，不改变候选归属、大小口径和显示内容。

## 三、清理报告的数值语义

### 不变量

清理模型固定为三个互不替代的数字：

- `expectedSize`：已通过验证、预计将处理的条目大小；
- `actualFreed`：已验证永久删除后实际计入的释放量；
- `trashedSize`：成功移入废纸篓但仍占用卷空间的条目大小。

任何字段为 0 都是合法事实，不能用另一个字段回填。`totalFreed` 为兼容旧调用点暂时保留，但只返回 `actualFreed` 并标记废弃，不再回退到预计值。

`CleanedItem(path:size:)` 这类无法表达结果状态的初始化器退出生产调用点，改用明确工厂：

- `.previewed(path:expectedSize:)`：`actualFreed = 0`；
- `.permanentlyRemoved(path:expectedSize:verified:)`；
- `.movedToTrash(path:expectedSize:verified:)`。

`CleanupReport` 初始化器使用可选覆盖值：未传时从成功条目求和，显式传入 0 时必须保留 0。失败条目的预计大小只出现在失败明细中，不伪装成已经处理的预计量。

### CLI 与历史

CLI 汇总不再使用一个 `totalFreed` 变量：

- dry-run 显示“预计可处理”；
- 永久删除显示“实际释放”；
- 使用废纸篓时单独显示“已移入废纸篓，清空后才释放”；
- 同时保留成功数、失败数和模块失败信息。

清理历史继续只累计 `actualFreed`，不把 dry-run 或废纸篓大小写入累计释放空间。SwiftUI 已有的实际释放/废纸篓拆分保持一致。

## 四、删除路径竞态防护

### 威胁边界

目标是防止“验证的是对象 A，真正执行时原路径已指向对象 B”导致误删。普通权限范围、允许根、受保护路径、扫描身份和大文件内容漂移规则保持不变。AI 仍不能影响删除护栏。

本方案不声称能够对抗已完全控制当前用户账户、可调试本进程或可读取其全部内存的攻击者；它保证应用不会仅凭一次路径校验就删除后来替换到该路径的不同对象。

### 原子隔离流程

新增 `SecureDeletionExecutor` 和可测试的 POSIX 文件系统适配层。每个条目按以下顺序执行：

1. `DeletionGuard` 完成允许根、保护路径和扫描身份检查，返回规范化父目录、最终组件与预期身份。
2. 使用 `open(..., O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)` 打开规范化父目录。
3. 通过 `fstatat(parentFD, name, AT_SYMLINK_NOFOLLOW)` 再次核对 device、inode、类型和需要强制的内容指纹。
4. 在同一父目录创建随机、权限为 `0700` 的 `.mac-cleaner-stage-<UUID>` 隔离目录并打开其目录 fd。
5. 使用 `renameat(parentFD, name, stageFD, name)` 把目标原子移动到隔离目录；同一父目录保证不跨卷。
6. 立即通过 `fstatat(stageFD, name, AT_SYMLINK_NOFOLLOW)` 核对隔离后的对象身份。只有与扫描身份完全一致才进入实际删除；不一致时绝不删除，并尝试原子回滚。回滚失败会在失败明细中给出隔离路径，避免对象静默丢失。
7. 永久删除使用基于目录 fd 的物理遍历器：目录通过 `openat(..., O_NOFOLLOW)` 进入，条目通过 `unlinkat` 自底向上移除，不再重新解析原始用户路径；符号链接只作为链接对象处理且根目标仍禁止为符号链接。
8. 废纸篓模式对已经隔离且复核过的唯一路径调用系统 `trashItem`。若调用失败，尝试回滚到原名；成功后以原路径消失且隔离路径消失作为验证依据。
9. 无论成功或失败都清理空的隔离目录；无法清理时记录诊断但不扩大删除范围。

隔离目录名不可预测且创建使用排他语义。关键安全属性是：原路径在 `renameat` 后即使被重新创建，也不会成为后续删除对象；后续操作只针对隔离后再次验证过的对象。

### 错误模型

保留现有权限、目标不存在、身份变化、内容变化等分类，并增加两类可操作失败：

- `stagingFailed`：无法创建隔离目录或原子移动；原目标未删除；
- `recoveryRequired`：隔离后复核失败且自动回滚失败；报告隔离路径供人工恢复。

dry-run 只执行全部只读验证，不创建隔离目录，也不改变文件系统。

## 五、结果搜索执行模型

### 索引生命周期

新增 Core 层 `ResultSearchIndex` actor，内部保存稳定顺序的预规范化 `SearchDocument` 和 ID 索引：

- 扫描结果首次进入结果页时，在非主线程构建全部文档一次；
- 普通文本、筛选和排序变化只构造轻量 `ResultSearchQuery`，不重建文档或 ID 字典；
- 单项 AI 状态变化只 upsert 对应文档；批量缓存加载完成后做一次批量 upsert；
- 索引不访问文件系统、不调用 AI，也不持久化。

### 查询与主线程提交

保留 150ms debounce。每次查询分配递增 generation：

1. MainActor 快照查询条件并启动异步查询；
2. actor 在非主线程完成规范化查询、过滤、评分和稳定排序；
3. 返回匹配 ID；
4. MainActor 只在 generation 仍为最新时，通过初始化时缓存的 `[String: CleanableItem]` 映射并更新 `visibleItems`；
5. 旧查询即使稍晚完成也不能覆盖新结果。

首次索引尚未就绪时保持当前全部条目，不在主线程回退重建。索引完成后自动提交当前最新查询。选择状态与搜索结果继续相互独立。

## 六、测试和性能门槛

所有可观察行为改动采用 Swift Testing 的红—绿—重构顺序。

### 扫描

- 专用执行器：峰值不超过 2、等待不占 worker、等待取消立即完成、运行取消停止遍历、抛错后槽位归还。
- 根规划：重复根、父子根、兄弟根、相似字符串前缀和规范化。
- 快照：父子目录大小、硬链接、符号链接、空目录、不可读分支和取消。
- Store：同根并发请求只构建一次、未规划路径回退、失败不缓存为成功。
- 标准模块全部使用临时 home 或注入根，不再在单元测试中遍历真实用户目录。
- 合成树中新旧大小完全一致，访问条目数至少降低 50%，实际 FTS 次数不超过规划根数加已记录回退数。

### 普通应用与卸载残留

- 应用目录：直接 app、一层分类目录、重复 bundle ID、损坏 Info.plist、本地化名称、身份缺失和系统目录排除。
- 应用缓存：动态 bundle 归属、厂商/产品边界、未知缓存保留、system-managed 标记、无前 30 截断和开发者候选合并不重复计数。
- 残留索引：每个根只枚举一次、每个 launch plist 只解析一次、重复路径去重、缓存命中不重新遍历。
- 归属策略：精确项可批量选择；共享、启发式、未知项不可批量选择；一个路径命中多个 app 时变为共享。
- 卸载竞态：切换 app 丢弃旧结果；应用本体与残留身份变化均拒绝移入废纸篓。
- 合成基准至少包含 200 个 app、5,000 个残留目录项和重复查询；残留根枚举次数与 app 数量无关，第二次查询同一 app 不新增 FTS 遍历。

### 报告与删除

- dry-run 的 `actualFreed == 0`；显式 0 不被预计值覆盖。
- 废纸篓大小不计入实际释放；永久删除验证成功才计入。
- CLI dry-run、永久删除和废纸篓三种输出分别断言。
- 临时目录集成测试覆盖文件、非空目录、硬链接、符号链接父目录和回滚。
- 在最终 `fstatat` 前替换目标时拒绝隔离；在隔离前替换时，隔离后身份复核拒绝删除并回滚；原路径后来新建的对象永不被后续步骤删除。

### 搜索

- 文档只在初建和 AI 状态变化时更新，普通查询不重建索引。
- 快速连续查询只提交最新 generation。
- 搜索不会改变选择状态或触发 AI。
- Release 基准包含 10,000 条目的文档构建、索引更新和 20 个固定查询；查询 p95 保持不超过 100ms且两轮顺序一致，并输出文档构建时间与批量 upsert 时间。

### 完整验证

按以下顺序运行新鲜验证：

1. 各任务相关的筛选测试；
2. `swift test`；
3. `swift run -c release MacCleanerBenchmarks`；
4. `xcodebuild test -project MacCleaner.xcodeproj -scheme MacCleanerApp -destination 'platform=macOS'`；
5. `swift run mac-cleaner clean --dry-run --dev-caches --yes`，只预览，不执行实际清理。

## 七、兼容性与回退

- 不增加第三方依赖，macOS 最低版本仍为 14.0。
- `ApplicationCatalogStore` 与 `ResidualDiscoveryIndex` 都是会话内缓存；退出页面或扫描结束即可释放，不写入用户文件清单。
- `DiskScanner` 同步 API 和 `CleanupReport.totalFreed` 暂时保留为兼容层，但生产调用点迁移到明确的新语义。
- 快照根失败时回退为单目录扫描；回退必须计数并出现在诊断中，不能静默制造重复遍历。
- 搜索索引失败时保留全部条目并允许重试，不在 MainActor 执行全量重建。
- 原子隔离或回滚存在任何不确定性时拒绝删除，并返回结构化失败；不降级到旧的 `removeItem(originalPath)`。

## 完成标准

- 未启用开发者模块时，普通应用缓存仍能按动态应用目录识别、完整展示且没有固定数量截断。
- 卸载器不会按 app 数量重复枚举全部残留根，第二次查看同一 app 复用发现结果和大小快照。
- 共享或启发式残留不会进入批量选择；应用本体和残留统一通过安全隔离后移入废纸篓。
- 标准扫描不再从 async 调用链进入同步 `concurrentPerform`，阻塞 FTS 不运行在 Swift 协作线程池。
- 合成重叠目录基准中，大小结果一致且访问条目数至少减少 50%。
- dry-run、废纸篓和永久删除不再共享虚假的“已回收”数值。
- 路径在验证后被替换时，不会删除替换对象；失败时有明确恢复信息。
- 结果页查询不在 MainActor 构建搜索文档或执行全量搜索，过期结果不能覆盖新查询。
- 相关测试、完整 SwiftPM 测试、Release 基准和 Xcode App 测试均通过；若有既存失败，必须单独记录并证明与本改动无关。
