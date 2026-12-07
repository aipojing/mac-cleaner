# 开发者磁盘回收：项目构建产物、扫描安全与遍历性能设计

**日期：** 2026-12-06

**状态：** 已确认设计；M1–M6 已实施并实测

**范围：** 2026-12-06 仓库审查发现的 11 个问题（方向 4 项、正确性 5 项、效率 2 项）

## 背景与实测基线

在一台以编程为主要用途的参考机器上（数据盘 926 GB，已用 733 GB），用 debug 构建跑了一次完整只读扫描，并用 `du` 独立测量做对照。

| 位置 | 实际占用 | 当前是否覆盖 |
|---|---|---|
| 项目内 Rust/Maven `target`（28 个，其中单个 68.8 GB） | 71.4 GB | 否 |
| 项目内 `node_modules`（484 个） | 23.2 GB | 否，被明确排除 |
| 项目内 `.venv`（15 个） | 4.1 GB | 否 |
| `~/.colima`（两个虚拟机数据盘） | 45 GB | 否；仅作为“大文件”出现 |
| `~/.codex`（`ops` 15 GB、`worktrees` 13 GB、会话约 10 GB） | 43 GB | 仅 `cache` 0.14 GB |
| `~/.claude/projects` | 9 GB | 否 |
| `~/.cache/uv` | 5.5 GB | 否 |
| 全局包缓存 | 42.5 GB | 是 |
| Android SDK 与 AVD | 39.4 GB | 是 |

扫描耗时基线（文件缓存已热）：

| 测量对象 | debug 墙钟 | debug 用户态 CPU | release 墙钟（M4 改动前） | release 用户态 CPU | release 峰值内存 |
|---|---|---|---|---|---|
| 完整扫描（含项目构建产物模块） | 471 秒 | 173 秒 | 370 / 234 秒 | 173 / 158 秒 | 1.90–1.91 GB |
| 仅 `dev-caches`（约 287 万个文件系统条目） | 353 秒 | 152 秒 | 270 / 253 / 178 秒 | 150–155 秒 | 1.34–1.72 GB |
| 仅 `large-files` | 146 秒 | 4.7 秒 | 93 秒 | 3.4 秒 | 237 MB |
| 同一批缓存目录的 `du -sk` | 97 秒 | 1.8 秒 | 78–141 秒（7 次） | 1.4–2.2 秒 | 7 MB |

release 列（A4.0）在 2026-12-07 测得：`swift build -c release` 产物，`/usr/bin/time -l` 计时，M4 改动前的二进制与改动后的二进制在同一时段交替运行。`du -sk` 的对象是 `MacCleanerBenchmarks --suite synthetic-tree dev-cache-roots` 列出的 20 个快照根。debug 时用户态 CPU 与 release 几乎相同，说明改动前的开销不在编译优化层面，而在逐条目的字符串规范化与字典操作上。

测量环境说明：参考机器在测量期间同时运行着其他工作负载（浏览器、虚拟机、其他构建任务，负载平均值 30–110），`du -sk` 同一命令七次结果在 78–141 秒之间波动，改动前的完整扫描两次分别为 370 秒与 234 秒。另外本机 `kern.maxvnodes` 为 263,168，小于 `dev-caches` 的条目数，所以每次遍历都会淘汰 vnode 缓存，“热缓存”只是文件数据块层面的热缓存。

## 决策摘要

1. 新增“项目构建产物”模块，按“产物目录 + 同级清单文件”识别可重建目录，命中后不再向内遍历。
2. 大文件模块不再把虚拟机磁盘、数据库、模型权重当作普通用户文件；容器运行时目录在大文件模块内拒绝删除。
3. 修正开发者缓存模块的五处问题：pnpm 路径、Go 模块缓存、Homebrew 旧版本判定、子扫描错误被吞、条目粒度过粗。
4. 重写遍历热路径：去掉逐文件的字符串规范化和身份字典，硬链接去重只对链接数大于 1 的对象生效。
5. 容器模块支持 Colima 与 OrbStack，通过 `docker` 命令展示并回收空间，不直接删除磁盘镜像文件。
6. AI 工具模块按真实占用结构列条目（工作树、归档会话、模型缓存），而不是只列一个 `cache` 目录。

本轮明确不处理：

- `dist`、`out`、`__pycache__` 这类名称有歧义或单个体积很小的目录。
- `~/.nvm`、`~/.rustup`、`~/.pyenv` 里旧版本工具链的识别。
- Docker 数据卷的清理（含用户数据，只展示不提供删除）。
- 跨启动持久化索引、FSEvents 增量扫描。
- 微信、飞书等非开发类应用数据。
- 图形界面的整体改版；只做新模块与新标签所需的最小展示。

## 一、项目构建产物模块

### 标识与注册

- `ModuleIdentifier` 新增 `projectArtifacts = "project-artifacts"`，显示名“项目构建产物”。
- 在 `ModuleRegistry.allModules` 中注册，位置在 `largeFiles` 之前。
- `CleanCommand.defaultCleanModules` 排除本模块，与大文件一致：`--all` 不包含，只能用 `--project-artifacts` 显式指定。
- `CleaningProfile.devSlimDown` 不加入本模块，原因同上。

### 识别规则

规则集中放在新文件 `Services/ProjectArtifactRules.swift`，供本模块和大文件模块共用。每条规则是“目录名 + 证据”，证据不满足就不算命中。

| 目录名 | 证据 | 生态标签 |
|---|---|---|
| `target` | 同级 `Cargo.toml`，或目录内有 `CACHEDIR.TAG` | `cargo` |
| `target` | 同级 `pom.xml` | `maven` |
| `node_modules` | 同级 `package.json` | `node` |
| `.venv`、`venv` | 目录内 `pyvenv.cfg` | `python-venv` |
| `.next`、`.nuxt`、`.turbo` | 同级 `package.json` | `node` |
| `.dart_tool` | 同级 `pubspec.yaml` | `dart` |
| `build` | 同级 `pubspec.yaml`、`build.gradle` 或 `build.gradle.kts` | `flutter` / `gradle` |
| `.gradle` | 同级 `settings.gradle(.kts)` 或 `build.gradle(.kts)` | `gradle` |
| `Pods` | 同级 `Podfile` | `cocoapods` |
| `.build` | 同级 `Package.swift` | `swiftpm` |

同一个 `target` 同时满足 `cargo` 和 `maven` 时取 `cargo`。

### 扫描流程

分两个阶段，都运行在现有的 `FileTraversalExecutor` 上。

**扫描根**：默认是主目录，可以改成一个或多个指定目录。

- 配置持久化到 `~/Library/Application Support/MacCleaner/project-roots.json`，由新的 `ProjectRootStore` 读写；文件不存在或为空数组时使用主目录。
- 图形界面在设置页提供目录列表的增删；命令行用可重复的 `--project-root <路径>` 覆盖本次运行，不写入配置。
- 根路径必须是已存在的绝对路径目录，且不能是 `/`、`/System`、`/usr`、`~/Library` 或它们的子路径；不合法的根在加载时被丢弃并记入 `ScanResult.issues`。
- 多个根互相包含时只保留最外层（复用 `TraversalRootPlanner.minimalRoots`）。
- 根可以位于外接卷上；每个根各自一次遍历，各自使用 `FTS_XDEV`。

**发现阶段**：对每个扫描根做一次 `fts` 遍历。

- 根是主目录时，跳过 `Library`、`.Trash` 和主目录下第一层的所有隐藏目录（这些归开发者缓存和 AI 工具模块管）。
- 跳过 `.git`、`.svn`、`.hg`。
- 只有目录名出现在规则表里时才做证据检查，其余目录零额外系统调用。
- 命中后记录路径并 `FTS_SKIP`，不进入该目录；`node_modules` 内嵌套的 `node_modules` 因此不会重复出现，而同一仓库内不同子包的 `node_modules` 会各自命中。

**测量阶段**：对每个命中目录调用 `context.directoryMeasurement(at:)`。本模块 `directorySizeRoots` 返回空，走已有的回退测量路径。小于 10 MB 的命中不产出条目。

### 条目内容

- `displayName`：`<项目目录名>/<产物目录名>`，后接陈旧提示（见下）。
- `subcategory`：生态标签。
- `evidenceTags`：`build-artifact`、`rebuildable`、生态标签，以及陈旧标签。
- “项目最近活动时间”取以下三者的最大值：清单文件的修改时间、产物目录的修改时间、`.git/index` 的修改时间（存在时）。
- `CleanableItem` 新增可选字段 `lastActivityDate: Date?`，默认 `nil`，只有本模块填写。命令行按天数筛选和界面排序都读这个字段。
- 标签只用于展示和检索：超过 7 天加 `stale-7d`，超过 30 天加 `stale-30d`，超过 90 天加 `stale-90d`；超过 7 天时在显示名后追加“（N 天未活动）”。

### Rust 增量编译缓存拆分

Rust 的 `target` 除了整体条目外，还为增量编译缓存单独产出子条目，让用户可以只删这一部分（依赖产物保留，重编译代价小得多）。

- 位置：`target/<profile>/incremental` 与 `target/<三元组>/<profile>/incremental`，只向下查两层，不做递归搜索。
- 大小达到 1 GB 才产出子条目；显示名为 `<项目目录名>/target/<profile>/incremental`，标签在父条目基础上加 `cargo-incremental` 与 `sub-artifact`。
- 子条目的 `lastActivityDate` 与父条目相同。

父子条目同时存在需要改动三处现有逻辑，规则集中到新的 `Services/CandidateCoverage.swift`：

1. `CandidateMerger` 第二阶段目前会删除被目录候选覆盖的后代项。改为：带 `sub-artifact` 标签、且覆盖它的目录候选属于同一模块时，保留该后代项。其余情况行为不变。
2. 总量统计（`ScanResult.totalSize`）与可回收估算（`PhysicalSizeCalculator`）在求和前先去掉“被集合内另一条目路径覆盖”的条目，父子不重复计数。
3. 选择与清理：选中父条目时，界面把其子条目显示为“已包含”并禁用勾选；清理前从待删列表里去掉被已选父条目覆盖的子条目，只删父目录一次。

### 清理

- 永久删除，不进废纸篓（内容可重建，进废纸篓不释放空间）。
- `DeletionPolicyCatalog` 为本模块返回的 `allowedRoots` 等于当前生效的扫描根列表（默认 `[home]`）；命令行 `--project-root` 指定的根在本次运行内同样作为允许根。
- `clean` 在调用 `Deleter` 之前对每个条目重新执行规则匹配；清单文件已消失或目录名不在规则表里的条目记为 `unsafeTarget` 失败，不删除。`incremental` 子条目按其所属 `target` 做同样的重新匹配，并要求路径形状符合上一节的两种位置。
- 现有的文件身份核对和符号链接拒绝逻辑照常生效。

### 命令行

- `scan --modules project-artifacts` 可用。
- `clean --project-artifacts` 默认只纳入 `lastActivityDate` 早于 7 天前的条目；`--stale-days N` 调整阈值，`--stale-days 0` 表示全部。`lastActivityDate` 为 `nil` 的条目不纳入。
- `--incremental-only`：Rust 项目只纳入 `incremental` 子条目，不纳入整个 `target`；其它生态不受影响。不加该参数时纳入整个 `target`，子条目按覆盖规则自动去掉。
- `--project-root <路径>` 可重复，覆盖本次运行的扫描根。
- `--yes` 不改变上述筛选。

## 二、大文件模块的安全边界

### 跳过已识别的构建产物

`LargeFileScannerModule` 遍历时对目录调用 `ProjectArtifactRules`，命中即 `FTS_SKIP`。构建产物由新模块负责，不再以零散大文件的形式出现。`DiskScanner.largeFiles(under:)` 做同样处理。

### 事实分类扩充

`classify` 在现有 `build-artifact`、`installer`、`archive`、`log`、`user-file` 之外增加，判断顺序在 `user-file` 之前：

| 标签 | 判定 |
|---|---|
| `vm-disk` | 路径位于 `~/.colima`、`~/.lima`、`~/.orbstack`、`~/Library/Containers/com.docker.docker` 之下；或扩展名为 `qcow2`、`vmdk`、`vdi`；或文件名为 `datadisk`、`diffdisk`、`basedisk`、`Docker.raw` |
| `database` | 扩展名为 `sqlite`、`sqlite3`、`db`，或同目录存在同名 `-wal` 文件 |
| `model-weights` | 扩展名为 `safetensors`、`gguf`、`ckpt`、`pt`、`onnx`，或路径包含 `/huggingface/hub/` |
| `tool-state` | 路径位于主目录第一层隐藏目录之下，且不属于以上三类 |

### 执行层约束

- `DeletionPolicyCatalog` 对 `largeFiles` 模块增加受保护子树：`~/.colima`、`~/.lima`、`~/.orbstack`、`~/.cache/huggingface/hub`。这些路径下的条目可以展示，删除时由 `DeletionGuard` 拒绝，失败信息指向对应的专门模块。
- `CleanupSelectionPolicy.isBulkEligible` 对带 `vm-disk`、`database`、`model-weights`、`tool-state` 任一标签的大文件条目返回 `false`。
- 图形界面结果列表对受保护子树下的条目禁用勾选框，并显示一行说明。

## 三、开发者缓存模块修正

1. **pnpm**：`~/Library/pnpm` 改为 `~/Library/pnpm/store`，并增加 `~/.local/share/pnpm/store`。扫描根、`directorySizeRoots`、`DeletionPolicyCatalog` 三处同步修改。
2. **Go 模块缓存**：
   - 路径来源：`go` 可执行时取 `go env GOMODCACHE`，否则取 `~/go/pkg/mod`。
   - 产出单个条目，覆盖整个模块缓存目录，不再只取 `cache` 子目录。
   - 清理：`go` 可执行时调用 `go clean -modcache`；否则先递归加上属主写权限再走 `Deleter`。
   - 位置校验（M4 期间补充）：`go clean -modcache` 不经过 `DeletionGuard`，所以扫描与清理都先校验解析后的 GOMODCACHE：不能是 `/`、主目录或其上级、主目录第一层的非隐藏目录本身（如 `~/Documents`）、`DeletionPolicyCatalog` 的受保护路径与子树，且目录内必须有 `cache/download`。不满足时扫描不产出条目，记一条原因为 `unsafe-location` 的 `ScanIssue`；清理记为 `unsafeTarget` 失败，不调用 `go clean`。
3. **Homebrew 旧版本**：以 `<prefix>/opt/<formula>` 符号链接指向的版本目录为“在用版本”，Cellar 里其余版本为候选。`opt` 链接不存在或无法解析时该公式不产出任何候选。不再按版本号排序判断。
4. **子扫描错误**：
   - `ScanResult` 新增 `issues: [ScanIssue]`，默认空数组；`ScanIssue` 包含路径、原因分类（权限不足、读取失败、命令不可用）和说明文字。
   - `DeveloperCachesModule` 与 `XcodeModule` 中的 `try? ... ?? []` 改为捕获错误并写入 `issues`；取消仍按取消传播。
   - 命令行在扫描摘要后把问题列到标准错误；`--json` 输出增加 `issues` 字段；图形界面在模块标题处显示“N 处未能读取”。
5. **粒度**：
   - `~/.pub-cache` 改为只列 `hosted`、`hosted-hashes`、`git` 三个子目录；`bin` 和 `global_packages` 不列。
   - `~/.cocoapods` 改为只列 `repos`。
   - `~/.m2/repository` 保持整目录。
6. **新增 uv**：`~/.cache/uv`，标签 `uv`。

## 四、遍历性能

### 热路径改动

`TraversalSnapshotBuilder.buildSynchronously`：

- 不再对每个条目调用 `standardizingPath`。根路径在进入循环前规范化一次；只有目录条目需要构造路径字符串。
- 用按 `fts_level` 索引的累加器栈代替以路径字符串为键的累加器字典；文件条目直接累加到栈顶。
- 默认记账模式下不再把每个文件的身份写入 `identities`，只保留目录的身份。候选条目的身份已经由 `FileMetadataIndex` 在 `recordIdentities` 时单独读取。
- `residualPhysicalObjects` 记账模式保持现状，因为 `ResidualDiscoverySnapshotBuilder` 依赖文件级记录（`ResidualDiscoverySnapshotBuilder.swift:279`）。
- 硬链接去重只在 `st_nlink > 1` 时查集合。
- `ScanProgress` 改为每进入一个目录上报一次。

`DiskScanner.ftsDirectorySize`：

- 去重键从字符串 `"dev:ino"` 改为数值结构体，同样只在 `st_nlink > 1` 时查集合。
- 进度上报改为按目录。

`LargeFileScannerModule`：只对目录条目和达到阈值的文件构造路径字符串；目录名比较使用 `fts_name`。

### 并发度

`FileTraversalExecutor.shared` 原先固定为 2。在基准程序里对 2、4、8 三档各跑一次，把结果记入本文件后再决定是否调整。实测后改为 4，数据与理由见下文“M4 实测结果”。

### 基准

`Benchmarks/MacCleanerBenchmarks` 新增两项：

- 合成目录树（50 万个文件、5 万个目录、其中 1 万个硬链接）的快照构建耗时与峰值内存。
- 同一棵树上 `du -sk` 的耗时，作为对照输出。

### M4 实测结果（2026-12-07）

全部为 release 构建。“改动前”是提交 `d39b4ee` 之上只加了基准程序的二进制，与改动后的二进制在同一时段交替运行；参考机器测量期间有其他负载（见“背景与实测基线”的测量环境说明），墙钟时间以多次结果的范围给出。

**合成目录树**（`MacCleanerBenchmarks --suite synthetic-tree`；50 万个文件条目、51,011 个目录、1 万个硬链接，实际占用 1.0 GB；单个快照根，单个遍历任务；每项 3 次）：

| 版本 | 墙钟 | 用户态 CPU | 系统态 CPU | 峰值常驻内存 |
|---|---|---|---|---|
| 改动前 | 25.4–29.5 秒 | 15.33–15.61 秒 | 4.5–5.4 秒 | 186 MB |
| 热路径改写后（`.utility`） | 10.3–10.9 秒 | 0.55–0.59 秒 | 4.1–4.4 秒 | 139 MB |
| 再加 `.userInitiated`（即最终提交的遍历代码） | 7.8–8.9 秒 | 0.52–0.56 秒 | 3.4–3.7 秒 | 139 MB |
| 试验：默认模式只记录目录身份（当时未提交，见下方复测） | 9.3–9.7 秒 | 0.18–0.22 秒 | 3.9–4.3 秒 | 31 MB |
| 对照：`du -sk` | 7.4–8.6 秒 | 0.11–0.12 秒 | 3.3–3.8 秒 | 1.5 MB |

**A4.4 / A4.5 复测（2026-12-07，默认模式只记录目录身份已提交）**：同一棵合成树（重新生成，50 万个文件条目、51,011 个目录、1 万个硬链接，`du -sk` 为 1,000,000 KB），三个 release 二进制在同一时段交替各跑 3 次；负载平均值 7–13。

| 版本 | 墙钟 | 用户态 CPU | 系统态 CPU | 峰值常驻内存（基准自报 / `time -l`） |
|---|---|---|---|---|
| 改动前（`8091d31`） | 22.96–23.00 秒 | 15.28–15.35 秒 | 3.07–3.09 秒 | 185.1 MB / 194.1 MB |
| 保留文件身份（`f6dd4b4`） | 6.35–6.50 秒 | 0.45 秒 | 2.65–2.69 秒 | 146.3 MB / 153.4 MB |
| 只记录目录身份（最终提交） | 6.06–6.15 秒 | 0.15 秒 | 2.65–2.67 秒 | 31.6 MB / 33.2 MB |
| 对照：`du -sk`（2 次） | 6.13–6.15 秒 | 0.09 秒 | 2.75–2.78 秒 | 1.5 MB |

峰值常驻内存比改动前下降 83%（185.1 → 31.6 MB），A4.4 达标；用户态 CPU 下降 99%。三个版本的 `allocated_bytes`（1,024,000,000）、`entry_count`（500,000）、目录数与访问条目数（551,011）完全一致。A4.5 由 `TraversalSnapshotEquivalenceTests` 的“默认模式：identities 只含目录路径”与“residualPhysicalObjects 模式输出与改动前逐字段一致”两项覆盖，达标。

回退测量路径（`DiskScanner.directorySizeAsync`，同一棵树）：改动前 9.9–10.5 秒、用户态 0.50 秒、峰值内存 69 MB；改动后 9.2–9.7 秒、用户态 0.12–0.13 秒、7.6 MB。

**参考机器**（`/usr/bin/time -l`）：

| 测量对象 | 改动前 | 改动后（最终提交） | 目标 |
|---|---|---|---|
| 仅 `dev-caches` 墙钟 | 178–270 秒 | 50.5 / 53.1 秒（相邻两次 `du -sk` 为 91.1 / 78.1 秒，比值约 0.6） | ≤ 同批 `du -sk` × 1.5 |
| 仅 `dev-caches` 用户态 CPU | 150–155 秒 | 4.8 / 5.1 秒 | — |
| 仅 `dev-caches` 峰值内存 | 1.34–1.72 GB | 1.17–1.18 GB | — |
| 仅 `large-files` 墙钟 | 93 秒（峰值内存 237 MB） | 51.4 秒（峰值内存 15 MB） | — |
| 完整扫描墙钟 | 234 / 370 秒 | 71.5 / 76.7 秒 | ≤ 180 秒 |
| 完整扫描用户态 CPU | 158 / 173 秒 | 8.5 秒 | — |
| 同批目录 `du -sk` | 78–141 秒 | 同左 | — |

改动前后的扫描结果逐条比较：`dev-caches` 20 个条目路径与大小完全一致；完整扫描 358 个条目中，差异只出现在扫描期间仍在变化的文件（运行中的 Colima 虚拟机磁盘、浏览器缓存、正在写入的会话记录挤掉第 50 个大文件）。

**并发度实验**（A4.7；均为 `.userInitiated`，只改 `FileTraversalExecutor.shared` 的上限）：

| 并发度 | 合成树（10 个顶层目录各一个快照根）墙钟 | 仅 `dev-caches` 墙钟 | 完整扫描墙钟 | 完整扫描系统态 CPU |
|---|---|---|---|---|
| 2 | 3.2 / 4.8 秒 | 69.8 / 76.9 秒 | 129 / 148 / 151 秒 | 119–136 秒 |
| 4 | 2.0 / 2.4 秒 | 84.4 / 63.3 秒 | 85.3 / 88.8 秒 | 146–148 秒 |
| 8 | 1.8 / 2.4 秒 | 72.1 / 63.1 秒 | 82.2 / 78.3 秒 | 173 秒 |

最终取值 4。完整扫描里项目构建产物发现、大文件枚举和各模块的快照根都要排队取遍历许可，2 个许可时它们互相等待；4 比 2 快约 40%。8 比 4 只再快约 6%，系统态 CPU 多约 18%，对机械硬盘或外接卷的并发元数据压力也更大。仅 `dev-caches` 时三档差异落在测量噪声内。

**与本节原设计不一致之处**：

- （已解决）上一轮默认记账模式仍记录每个文件的身份。现已按本节设计改为只记录目录身份，复测数据见上文“A4.4 / A4.5 复测”。为此修改了 `TraversalSnapshotStoreTests` 中三处断言（`hardLinksWithSameDeviceAndInodeCountOnce`、`symbolicLinksAreRecordedWithoutFollowingTargets`、`physicalObjectAccountingIsOptInForResidualDiscoveryOnly`）：默认模式改为断言不含文件与符号链接身份，原有意图（硬链接身份相等、符号链接不跟随目标且大小按链接本身计、文件 inode 正确）改在 `residualPhysicalObjects` 模式下断言。生产代码中读 `identities` 的只有 `ResidualDiscoverySnapshotBuilder`（使用 residual 模式，且只按目录候选路径读取）。真实 `dev-caches` 扫描的峰值内存未在本次复测。
- 增加了两处本节没有列出的改动，均有单独提交：遍历线程 QoS 从 `.utility` 改为 `.userInitiated`；并发度从 2 改为 4（见上）。
- Rust `incremental` 不再单独测量：`TraversalSnapshotStore.measurements(at:including:)` 在测量 `target` 的同一次遍历里给出子目录大小（每个子目录各自做硬链接去重，结果与单独遍历一致）。
- `DiskScanner.largeFiles(under:)` 未改：生产代码没有调用方，只有测试使用。

**瓶颈判断**（推断）：最终提交的 `dev-caches` 扫描用户态 CPU 约 5 秒，系统态 CPU 44–49 秒，与 `du -sk` 的系统态 CPU（45–71 秒）同一量级；剩余时间应当主要花在 `fts_read` 内部的 `getdirentries` 与逐条 `lstat` 上，即系统调用本身的下限。扫描墙钟低于 `du -sk`，是因为 20 个快照根由 4 个遍历任务并行处理，而 `du` 是单线程。再往下需要换遍历方式（例如 `getattrlistbulk` 批量取属性，或跨启动的持久化索引），不在本轮范围内。

## 五、容器运行时

### 检测

- `isAvailable`：`docker` 可执行，或存在 `~/.colima`、`~/.orbstack`、`~/Library/Containers/com.docker.docker` 任一目录。
- 通过 `docker context ls --format json` 枚举上下文，逐个执行 `docker --context <名称> system df --format json`。所有命令走 `ShellExecutor`。
- 上下文不可达（运行时未启动）时产出一条说明条目，标签 `runtime-stopped`，不可选择；不自动启动运行时。

### 条目

沿用 `IOSSimulatorsModule` 的虚拟条目做法（无文件身份）。每个上下文最多四条：

| 条目 | 清理命令 | 批量资格 |
|---|---|---|
| 构建缓存 | `docker builder prune -f` | 是 |
| 悬空镜像 | `docker image prune -f` | 是 |
| 全部未使用镜像 | `docker image prune -a -f` | 否 |
| 已停止的容器 | `docker container prune -f` | 否 |

数据卷只在说明里给出占用，不提供删除。

### 宿主机空间

镜像清理后虚拟机磁盘文件不一定缩小。实施时需要在 Colima 上验证：清理前后分别测量 `datadisk` 的实际占用；如果没有下降，在清理流程末尾对该上下文执行一次虚拟机内的 `fstrim`，并把验证结果记入本文件。

### 保留

现有 Docker Desktop 的 `buildx`、应用缓存、日志条目保持不变。`Docker.raw` 条目改为纯说明，不再进入清理列表后再报失败。

### M5 实施记录（2026-12-07）

实现位置：`ContainerRuntimeScanner`（扫描）、`ContainerRuntimeCleaner`（清理与 Colima 宿主机磁盘检查）、`ContainerRuntimeItem`（虚拟条目编码）、`DockerOutputParser`、`ContainerPruneAction`（命令唯一来源）、`ContainerToolLocating`，由 `DockerModule` 接入。

与上文设计的细化与偏差：

- **虚拟路径**：`docker-context:<上下文>/<动作>`。最初用 `docker-context://`，真机扫描发现 `CandidateMerger` 用 `standardizingPath` 规范化路径，双斜杠被合并，清理时无法再识别条目；改为规范化的不动点，并加了回归测试（`virtualPathsSurviveMerging`）。
- **悬空镜像的大小**：`system df` 汇总不给悬空镜像，只在镜像可回收量大于 0 时再执行一次 `system df -v --format json`，统计“无仓库名与标签、未被容器使用”的镜像的 `UniqueSize`（该字段异常为负数时退回 `Size - SharedSize`）。悬空镜像挂在“全部未使用镜像”之下（带 `sub-artifact`），模块合计不重复计数，两者同选时只执行 `image prune -a -f`。
- **数据卷**：每个上下文一条说明条目（大小记 0，名称里给出 docker 报告的占用），不可选择。
- **说明条目**：数据卷、`runtime-stopped`、Docker Desktop `Docker.raw` 都带 `informational` 标签；`CleanupSelectionPolicy.isSelectable` 为 false，图形界面禁用勾选、交互式命令行不列出，`clean` 也会拒绝。
- **同一端点的多个上下文**只统计第一个，避免重复计数与重复清理。
- **宿主机空间**：Colima 上下文清理成功后测量 `~/.colima/_lima/_disks/<实例>/datadisk` 的分配大小（`st_blocks × 512`）；没有下降时执行 `colima ssh --profile <profile> -- sudo fstrim -a` 并再测一次，前后数值写入 `CleanupReport.notes`（命令行与图形界面都展示）。A5.7 实测确认仅 prune 不会回缩、需要 fstrim（见下）；按“未下降才执行”实现。
- **构建缓存显示值**（M6 期间处理）：`docker builder prune -f`（不带 `-a`）只清理悬空构建缓存，而条目大小取 `system df` 的 Build Cache 可回收量（全部未使用缓存），实际释放可能小于显示值。只读命令无法可靠给出与 `builder prune -f` 一致的数字（`system df -v` 的 BuildCache 记录只有 `CacheType`、`InUse`、`Shared`、`LastUsedAt` 等字段，没有“悬空”判定；参考机器 `colima-server-deploy` 的 43 条记录全部 `InUse=false`），因此不改数字，在条目显示名后注明“（实际释放以 docker 输出为准，可能小于显示值）”。清理报告的“实际释放”仍取 docker 输出的 `Total reclaimed space`。
- **扫描超时**（M6 期间处理）：扫描类 docker 命令（`context ls`、`system df`、`system df -v`）经 `TimeoutShellExecutor` 加 15 秒时限，超时记 `ScanIssue.timedOut`，只跳过该命令所属的上下文；prune 与 `colima ssh` 不加时限。`ProcessRunner` 在任务取消时终止子进程（2 秒后补 SIGKILL）并立即返回，不等待管道 EOF，没有重新引入 `waitUntilExit`。

验收状态：

| 编号 | 状态 | 依据 |
|---|---|---|
| A5.1 | 通过 | `ContainerRuntimeScanTests.producesItemsPerContextWithReportedSizes`、`volumesAreInformationalOnly` |
| A5.2 | 通过 | `unreachableContextProducesStoppedItem`、`throwingContextCommandIsRecorded` |
| A5.3 | 通过 | `ContainerRuntimeCleanTests.buildCacheUsesContextScopedBuilderPrune` |
| A5.4 | 通过 | `bulkEligibilityFollowsDesign` |
| A5.5 | 通过 | `noCommandEverTouchesVolumes`（对全部条目类型执行清理，检查实际执行的命令与 `ContainerPruneAction` 全部参数） |
| A5.6 | 通过 | `colimaDirectoryMakesModuleAvailable` |
| A5.7 | 通过 | 手动执行同样两条命令实测，数值见下；未经图形界面清理流程 |

**参考机器只读对照**（2026-12-07，Docker CLI 29.4.0，Colima 两个 profile 均在运行）：

| 上下文 | `system df` 镜像可回收 | 容器可回收 | 数据卷占用 | 构建缓存可回收 | 扫描条目 |
|---|---|---|---|---|---|
| `colima` | 17.66GB | 156.4MB | 11.27GB | 96.25MB | 构建缓存 96,250,000；全部未使用镜像 17,660,000,000；悬空镜像 30,610,000；已停止的容器 156,400,000；数据卷说明 |
| `colima-server-deploy` | 4.39GB | 0B | 0B | 3.296GB | 构建缓存 3,296,000,000；全部未使用镜像 4,390,000,000 |
| `default`（`/var/run/docker.sock`） | 无法连接 | — | — | — | `runtime-stopped` 说明条目 + issue |

`scan --modules docker` 模块合计 25,599,555,216 字节 = 上表各可回收条目 + `~/.docker/buildx`（905,216），悬空镜像未重复计入。宿主机 `du -sk`：`colima` datadisk 38,755,356 KB，`colima-server-deploy` datadisk 6,687,440 KB。`clean --profile 开发环境瘦身 --dry-run --yes` 只纳入两条构建缓存与悬空镜像（另跳过 5 项需逐项确认的条目），未执行任何 docker 清理命令。

**A5.7 实测**（`colima-server-deploy`，手动执行 `docker --context colima-server-deploy builder prune -f`，再执行 `colima ssh --profile server-deploy -- sudo fstrim -av`）：

| 时点 | `system df` 构建缓存（总量 / 可回收） | `datadisk` 宿主机占用（`du -sk`） |
|---|---|---|
| 清理前 | 5.122GB / 3.296GB | 6,687,440 KB |
| prune 后 | 1.825GB / 0B | 6,687,440 KB（未变化） |
| fstrim 后 | 同上 | 3,858,024 KB |

- prune 输出 `Total: 3.296GB`，与清理前 `system df` 的可回收量一致；这次没有出现“实际释放小于显示值”。
- 只执行 prune 时宿主机占用不变，必须 fstrim 才回缩（数据盘上 trim 了 4.7 GiB，宿主机占用下降约 2.83 GB）。现有“未下降才执行 fstrim”的流程因此每次都会执行，结论是保留该流程。
- 清理后运行中的容器仍在运行，镜像数量不变（14 个）。

## 六、AI 工具数据

清单调整（`AIToolCachesModule.makeTools`）：

- **Codex**
  - `~/.codex/worktrees/*`：每个工作树一条。扫描时执行 `git status --porcelain`，有未提交改动的加标签 `uncommitted-changes`，不具备批量资格。清理优先用 `git worktree remove`；主仓库无法定位时直接删除目录。
  - `~/.codex/archived_sessions`：整目录一条，数据路径，进废纸篓。
  - `~/.cache/codex-runtimes`：缓存路径。
  - `~/.codex/ops/*`：每个任务目录一条。这是用户的工作产出（交接包、证据归档、压测数据等），不是缓存。标签 `user-work`，显示名带目录修改日期。
  - `~/.codex/sessions/<年>/<月>`：每个月一条会话记录。标签 `session-history`。
  - 以上两类都是数据路径：删除进废纸篓，不具备批量资格，命令行 `clean --ai-caches` 与 `--all` 都不纳入，只能在图形界面逐项勾选。
- **Claude Code**
  - 删除不存在的 `~/.claude/.cache`。
  - `~/.claude/projects/*`：每个项目的会话记录一条，数据路径，进废纸篓，不具备批量资格。
- **HuggingFace**
  - `~/.cache/huggingface/hub/models--*`：每个模型一条，删除整个模型目录（含 `blobs` 与 `snapshots`），避免留下失效符号链接。

`DeletionPolicyCatalog` 的允许根随清单自动更新（现有机制）。

### M6 实施记录（2026-12-07）

实现位置：`AIToolDataLayout`（路径形状、标签、允许根与容器目录的唯一来源）、`AIToolDataScanner`（条目化扫描）、`CodexWorktree`（检出发现、主仓库定位、`git status` 判定）、`CodexWorktreeCleaner`（工作树清理），由 `AIToolCachesModule` 接入；`CleanupSelectionPolicy` 与 `DeletionPolicyCatalog` 各加一处。

与上文设计的细化与偏差：

- **工作树条目的粒度**：参考机器 `~/.codex/worktrees` 下 223 个目录中 206 个只剩 `.codex-worktree-name`（工作树已被移除后的空壳），这些不产出条目。每个 `<名称>` 目录一条，其中可以有多个 git 检出（直接子目录、含以 `gitdir:` 开头的 `.git` 文件）。
- **状态判定**：对每个检出执行 `git --no-optional-locks -C <检出> status --porcelain`（不刷新索引文件，15 秒时限）。任一检出有输出即 `uncommitted-changes`；命令不可用、失败或超时标 `git-status-unknown` 并写一条 issue（超时为 `timed-out`）。两者都不具备批量资格（后者为保守新增）。显示名分别追加“（有未提交改动）”“（未能确认是否有未提交改动）”。
- **工作树清理**：先用 `Deleter` 试运行校验目录（允许根、身份未变、不是符号链接），通过后对每个检出执行 `git --git-dir <主仓库公共目录> worktree remove <检出>`（不带 `--force`，有改动或未跟踪文件时 git 拒绝），再把剩下的目录移入废纸篓。主仓库公共目录由检出的 `gitdir` 与其 `commondir` 得到；git 拒绝或主仓库不存在时，检出随目录一起进废纸篓（改动可恢复），报告说明里提示用 `git worktree prune` 清理主仓库记录。所有检出都由 git 移除时报告记为永久释放，否则按废纸篓计。
- **`archived_sessions` 不具备批量资格**：设计只把 ops 与 sessions 列为“逐项勾选”，归档会话同为会话记录，按同样规则处理（标签 `session-history`），偏保守。
- **Claude Code 项目会话**同样带 `session-history`，不具备批量资格。HuggingFace 模型（`model-cache`）与 `~/.cache/codex-runtimes` 具备批量资格；`datasets--*` 不列（设计只要求模型）。
- **清理前重新校验**：只接受 manifest 精确路径，或符合 `AIToolDataLayout.kind(of:)` 形状的路径（`worktrees/<名>`、`ops/<名>`、`sessions/<四位年>/<01–12>`、`archived_sessions`、`projects/<名>`、`hub/models--*`），其余记 `unsafeTarget`。容器目录（`~/.codex/worktrees`、`ops`、`sessions`、`~/.claude/projects`、`hub`）在本模块策略里是受保护的精确路径。
- **共享快照根**：上述容器目录与 `archived_sessions` 声明为 `directorySizeRoots`，条目大小取自同一次遍历。
- **命令行交互模式**（`InteractiveCommand`）仍列出这些条目供逐项勾选，与大文件受限条目的现有处理一致；`clean` 的 `--ai-caches`、`--all` 与内置方案都跳过它们。
- **其余**：所有删除进废纸篓（模块原有行为）；`~/.claude/.cache` 已从清单删除。

验收状态：

| 编号 | 状态 | 依据 |
|---|---|---|
| A6.1 | 通过 | `AIToolDataScanTests.worktreesProduceOneItemEach`；真实 git：`CodexWorktreeGitIntegrationTests.cleanWorktreeIsRemovedThroughGit` |
| A6.2 | 通过 | `opsAndSessionsAreItemized` |
| A6.3 | 通过 | `claudeProjectsAreItemized`、`AIToolDataCleanTests.claudeProjectGoesToTrash` |
| A6.4 | 通过 | `huggingFaceModelIsRemovedWhole`（删除后遍历 hub 无失效符号链接） |
| A6.5 | 通过 | `configurationPathsAreRejected`（`DeletionGuard` 与模块清理两层） |
| A6.6 | 通过 | `opsAndSessionsAreNotBulkEligible`；`AIToolDataCLITests.restrictedItemsAreExcluded`（`clean --ai-caches` 与 `clean --all` 两种参数） |
| A6.7 | 通过 | `opsAndSessionsGoToTrash`（`trashedSize` 等于条目合计，`actualFreed` 为 0） |

**参考机器只读对照**（2026-12-07，debug 构建 `scan --modules ai-caches --json`，墙钟 23.8 秒，0 条 issue；`du -sk` 紧随其后执行）：

| 位置 | 条目 | 扫描合计（字节） | `du -sk`（KB） | 差异 |
|---|---|---|---|---|
| `~/.codex/worktrees` | 17（无改动 14，有改动 3；206 个空壳未列） | 13,817,241,600 | 13,493,400 | 0 |
| `~/.codex/ops` | 396（397 个目录，1 个空目录未列） | 16,226,353,152 | 15,846,060 | 12 KB |
| `~/.codex/sessions` | 9（2026-04 至 2026-12） | 3,572,187,136 | 3,488,464 | 0 |
| `~/.codex/archived_sessions` | 1 | 2,559,295,488 | 2,499,312 | 0 |
| `~/.claude/projects` | 105（106 个目录，1 个空目录未列） | 15,443,697,664 | 15,086,064 | 4.3 MB（0.03%，扫描与 `du` 之间正在写入的会话文件） |
| `~/.cache/huggingface/hub` | 2 个模型 | 2,128,240,640 | 2,078,364 | 4 KB（hub 根目录的 `CACHEDIR.TAG`） |
| `~/.cache/codex-runtimes` | 1 | 1,373,507,584 | 1,341,316 | 0 |

模块合计 538 条、62,459,408,384 字节（含原有 manifest 条目，如 `~/.qoder` 5.84 GB、`~/.trae` 0.97 GB、`~/.codex/cache` 0.15 GB）。`clean --ai-caches --yes --dry-run`：538 项候选，跳过 514 项需逐项确认的条目（ops 396 + sessions 9 + 归档 1 + Claude 105 + 有改动的工作树 3），纳入 24 项共 16.9 GB（无改动的工作树 14、HuggingFace 模型 2、`codex-runtimes`、`.codex/cache` 及其他 manifest 缓存），未执行任何 git 或删除操作。

### 遗留加固（2026-12-07）

- **隔离 home 下的删除策略**：`XcodeModule`、`AndroidSDKModule`、`SystemLogsModule`、`AIToolCachesModule` 以及同样使用无参 `Deleter()` 的 `DockerModule`（常规文件条目）和 `ApplicationCachesModule`（公开初始化器）改为按模块 home 构造 `DeletionPolicyCatalog`；`DeletionPolicyCatalog` 新增 `androidEnvironment` 参数，Android 允许根与模块注入的环境变量一致。测试：`IsolatedHomeCleanTests`（每个模块一条隔离 home 清理夹具条目，另有 `ANDROID_HOME` 注入一条）。
- **命令超时**：见上文 M5 实施记录的“扫描超时”。测试：`ShellTimeoutTests`（不响应取消的卡住命令按时返回；真实 `sh -c 'sleep 30'` 在超时与任务取消后子进程被终止；启动前已取消不启动进程）、`ContainerRuntimeTimeoutTests`（`system df`、`context ls`、`system df -v` 卡住各一条；prune 耗时超过扫描时限照常完成）。
- **构建缓存显示值**：见上文 M5 实施记录。测试：`ContainerRuntimeTimeoutTests.buildCacheExplainsReclaimDifference`。

### G2 覆盖率（2026-12-07）

`swift test --enable-code-coverage`（844 个测试全部通过）。Core 文件取测试包的覆盖数据；CLI 文件取 CLI 集成测试启动的已插桩 `mac-cleaner` 二进制写出的数据（`llvm-cov export .build/debug/mac-cleaner -instr-profile …/default.profdata`）。范围是 `git diff --name-only main...HEAD -- Sources` 中的 Core 与 CLI 文件，按文件的行覆盖率统计（不是只统计改动行）。Core 58 个文件合计 6,829 / 7,079 行，96.5%。

| 文件 | 行覆盖率 | 覆盖 / 总行 |
|---|---|---|
| `MacCleanerCLI/Commands/CLIEnvironment.swift` | 100.0% | 38/38 |
| `MacCleanerCLI/Commands/CleanCommand.swift` | 85.0% | 221/260 |
| `MacCleanerCLI/Commands/InteractiveCommand.swift` | 0.0% | 0/203 |
| `MacCleanerCLI/Commands/ScanCommand.swift` | 95.1% | 135/142 |
| `MacCleanerCore/Commands/ModuleRegistry.swift` | 94.6% | 70/74 |
| `MacCleanerCore/Models/CleanableItem.swift` | 97.4% | 113/116 |
| `MacCleanerCore/Models/CleanupReport.swift` | 98.5% | 129/131 |
| `MacCleanerCore/Models/CleanupRunFacts.swift` | 100.0% | 42/42 |
| `MacCleanerCore/Models/CleanupSelectionPolicy.swift` | 97.7% | 42/43 |
| `MacCleanerCore/Models/ContainerRuntime.swift` | 100.0% | 71/71 |
| `MacCleanerCore/Models/ModuleIdentifier.swift` | 100.0% | 41/41 |
| `MacCleanerCore/Models/ScanContext.swift` | 85.0% | 34/40 |
| `MacCleanerCore/Models/ScanIssue.swift` | 100.0% | 5/5 |
| `MacCleanerCore/Models/ScanResult.swift` | 100.0% | 9/9 |
| `MacCleanerCore/Models/TraversalSnapshot.swift` | 100.0% | 28/28 |
| `MacCleanerCore/Modules/AIToolCachesModule.swift` | 99.0% | 288/291 |
| `MacCleanerCore/Modules/AndroidSDKModule.swift` | 97.9% | 331/338 |
| `MacCleanerCore/Modules/ApplicationCachesModule.swift` | 96.4% | 188/195 |
| `MacCleanerCore/Modules/DeveloperCachesModule.swift` | 95.9% | 305/318 |
| `MacCleanerCore/Modules/DockerModule.swift` | 96.5% | 302/313 |
| `MacCleanerCore/Modules/GoModuleCache.swift` | 90.1% | 118/131 |
| `MacCleanerCore/Modules/HomebrewOldVersions.swift` | 100.0% | 34/34 |
| `MacCleanerCore/Modules/LargeFileScannerModule.swift` | 97.7% | 335/343 |
| `MacCleanerCore/Modules/ProjectArtifactsModule.swift` | 98.8% | 159/161 |
| `MacCleanerCore/Modules/SystemLogsModule.swift` | 95.9% | 189/197 |
| `MacCleanerCore/Modules/XcodeModule.swift` | 97.1% | 297/306 |
| `MacCleanerCore/Services/AIToolDataLayout.swift` | 100.0% | 64/64 |
| `MacCleanerCore/Services/AIToolDataScanner.swift` | 99.4% | 164/165 |
| `MacCleanerCore/Services/CandidateCoverage.swift` | 96.9% | 31/32 |
| `MacCleanerCore/Services/CandidateMerger.swift` | 95.0% | 95/100 |
| `MacCleanerCore/Services/CodexWorktree.swift` | 91.8% | 78/85 |
| `MacCleanerCore/Services/CodexWorktreeCleaner.swift` | 97.0% | 64/66 |
| `MacCleanerCore/Services/ContainerRuntimeCleaner.swift` | 93.5% | 129/138 |
| `MacCleanerCore/Services/ContainerRuntimeItem.swift` | 100.0% | 81/81 |
| `MacCleanerCore/Services/ContainerRuntimeScanner.swift` | 87.3% | 151/173 |
| `MacCleanerCore/Services/ContainerToolLocator.swift` | 96.8% | 30/31 |
| `MacCleanerCore/Services/Deleter.swift` | 95.4% | 165/173 |
| `MacCleanerCore/Services/DeletionPolicyCatalog.swift` | 100.0% | 123/123 |
| `MacCleanerCore/Services/DiskScanner.swift` | 93.8% | 244/260 |
| `MacCleanerCore/Services/DockerOutputParser.swift` | 96.9% | 126/130 |
| `MacCleanerCore/Services/FileTraversalExecutor.swift` | 94.5% | 326/345 |
| `MacCleanerCore/Services/LargeFileClassifier.swift` | 100.0% | 58/58 |
| `MacCleanerCore/Services/LargeFileProtection.swift` | 100.0% | 32/32 |
| `MacCleanerCore/Services/OwnerWritePermission.swift` | 92.0% | 23/25 |
| `MacCleanerCore/Services/PhysicalSizeCalculator.swift` | 92.2% | 71/77 |
| `MacCleanerCore/Services/ProcessRunner.swift` | 94.4% | 238/252 |
| `MacCleanerCore/Services/ProjectArtifactDiscovery.swift` | 97.2% | 70/72 |
| `MacCleanerCore/Services/ProjectArtifactItemFactory.swift` | 97.3% | 108/111 |
| `MacCleanerCore/Services/ProjectArtifactRules.swift` | 100.0% | 46/46 |
| `MacCleanerCore/Services/ProjectArtifactSelection.swift` | 100.0% | 24/24 |
| `MacCleanerCore/Services/ProjectRootStore.swift` | 98.2% | 107/109 |
| `MacCleanerCore/Services/ScanCoordinator.swift` | 100.0% | 269/269 |
| `MacCleanerCore/Services/ScanProgress.swift` | 100.0% | 40/40 |
| `MacCleanerCore/Services/ScanResultFilter.swift` | 100.0% | 12/12 |
| `MacCleanerCore/Services/ScanTraversalExclusions.swift` | 100.0% | 5/5 |
| `MacCleanerCore/Services/SubscanSupport.swift` | 95.2% | 80/84 |
| `MacCleanerCore/Services/TimeoutShellExecutor.swift` | 92.8% | 128/138 |
| `MacCleanerCore/Services/TraversalAccounting.swift` | 97.9% | 46/47 |
| `MacCleanerCore/Services/TraversalSnapshotAccumulator.swift` | 98.5% | 134/136 |
| `MacCleanerCore/Services/TraversalSnapshotBuilder.swift` | 97.4% | 76/78 |
| `MacCleanerCore/Services/TraversalSnapshotStore.swift` | 96.3% | 257/267 |
| `MacCleanerCore/Services/UnavailableShellExecutor.swift` | 100.0% | 4/4 |

低于 80% 的只有 `InteractiveCommand.swift`（0%）：交互式终端界面，读取键盘输入并需要真实 TTY，测试不启动它；本分支对它的改动只是用已有测试覆盖的 `CleanupSelectionPolicy.isSelectable` 过滤列表，按“界面文件”例外处理。补测试前低于 80% 的 `ScanProgress`、`AndroidSDKModule`、`TraversalSnapshotBuilder`、`ModuleIdentifier`、`ScanCommand` 已由 `CoverageGapTests`、`AndroidSDKFixtureScanTests`、`ScanCommandCLITests` 补齐。App 目标的改动文件（`ResultsView`、`ItemRowView`、`CleanupView`、`ProjectRootsSettingsView`、`SettingsView`、`SettingsNavigation`、`ModuleIdentifier+UI`、两份 `Localizable.strings`、`ResultsViewModel`、`CleanupViewModel`、`ProjectRootsSettingsViewModel`）不在 SwiftPM 覆盖数据内，未统计；App 测试（xcodebuild，124 个）全部通过。

## 验收标准

每条都要能用测试或命令直接验证。除特别说明外，文件系统相关测试使用临时目录夹具，命令行集成测试使用 `MAC_CLEANER_HOME` 隔离。

### M1 项目构建产物

- **A1.1** 夹具含 `proj/Cargo.toml` 与 `proj/target/`（20 MB）时，扫描产出一条 `subcategory == "cargo"` 的条目，路径为 `proj/target`。
- **A1.2** 夹具只有 `stuff/target/`、没有任何清单文件或 `CACHEDIR.TAG` 时，不产出条目。
- **A1.3** 规则表每一行各有一个命中用例和一个缺少证据的不命中用例。
- **A1.4** `a/node_modules/b/node_modules` 只产出 `a/node_modules` 一条；`mono/packages/x/node_modules` 与 `mono/packages/y/node_modules` 各产出一条。
- **A1.5** 发现阶段不读取命中目录内部：在命中目录内放一个无读权限的子目录，扫描不报错且遍历计数不包含其内部条目。
- **A1.6** 位于 `Library/`、`.Trash/`、主目录第一层隐藏目录下的匹配目录不产出条目。
- **A1.7** 小于 10 MB 的命中不产出条目。
- **A1.8** 清单文件修改时间在 10 天前且无 `.git` 时，条目带 `stale-7d` 不带 `stale-30d`；45 天前时带 `stale-7d` 与 `stale-30d`；100 天前时三个都带；3 天前时都不带。四种情况下 `lastActivityDate` 都等于清单文件的修改时间。
- **A1.9** 扫描后删掉清单文件再执行清理：该条目记为失败，原因 `unsafeTarget`，目录仍然存在。
- **A1.10** 扫描后把产物目录替换成同名新目录再执行清理：记为失败，原因 `identityChanged`。
- **A1.11** `clean --all --yes --dry-run` 的输出不包含本模块的任何条目。
- **A1.12** 夹具含活动时间为 3 天前和 10 天前的两个项目时，`clean --project-artifacts --yes --dry-run` 只包含 10 天前的那个；加 `--stale-days 0` 后两个都包含；加 `--stale-days 30` 后都不包含。
- **A1.13** 在参考机器上，`scan --modules project-artifacts` 报告的总量与 `du` 对同一批目录的合计相差不超过 2%，并且包含那个约 69 GB 的 `target` 及其约 39 GB 的 `incremental` 子条目。
- **A1.14** 夹具 `proj/target/debug/incremental` 为 1.2 GB（稀疏文件）时，扫描同时产出 `proj/target` 与 `proj/target/debug/incremental` 两条，后者带 `cargo-incremental` 与 `sub-artifact`；为 200 MB 时只产出 `proj/target`。
- **A1.15** `proj/target/aarch64-apple-darwin/release/incremental` 达到阈值时同样产出子条目；`proj/target/debug/build/x/incremental` 不产出。
- **A1.16** A1.14 的夹具中，模块 `totalSize` 等于 `proj/target` 的大小，不是父子之和。
- **A1.17** 同时选中父子两条执行清理：`Deleter` 只收到父条目，报告里成功数为 1，`proj/target` 不存在。
- **A1.18** 只选子条目执行清理：`incremental` 目录不存在，`proj/target/debug/deps` 仍然存在。
- **A1.19** 不带 `sub-artifact` 标签的后代项仍然被 `CandidateMerger` 第二阶段删除（现有测试不改断言即通过）。
- **A1.20** `clean --project-artifacts --incremental-only --stale-days 0 --yes --dry-run` 对 Rust 项目只包含 `incremental` 子条目，对 Node 项目照常包含 `node_modules`。
- **A1.21** 没有配置文件时扫描根为主目录；配置为 `[A, A/sub, B]` 时实际遍历根为 `A` 与 `B`。
- **A1.22** 配置里含 `/`、`~/Library/x`、不存在的路径、相对路径时，这些根被丢弃，`issues` 各有一条记录，其余合法根照常扫描。
- **A1.23** `scan --modules project-artifacts --project-root <夹具目录>` 只返回该目录下的命中，且不修改 `project-roots.json`。
- **A1.24** 扫描根为 `B` 时，位于 `B` 之外的匹配目录在清理时被 `DeletionGuard` 以 `unsafeTarget` 拒绝。

### M2 大文件安全

- **A2.1** 夹具 `~/.colima/_lima/_disks/x/datadisk`（稀疏文件，超过阈值）被列出时带 `vm-disk` 标签，不带 `user-file`。
- **A2.2** 对 A2.1 的条目执行清理：失败，原因 `unsafeTarget`，文件仍然存在。
- **A2.3** `big.sqlite` 带 `database`；`model.safetensors` 带 `model-weights`；`~/.sometool/blob.bin` 带 `tool-state`。
- **A2.4** 上述四类标签的条目 `isBulkEligible` 为 `false`；普通 `user-file` 条目为 `true`。
- **A2.5** 位于已识别构建产物目录内的超阈值文件不出现在大文件结果里。
- **A2.6** 在参考机器上，大文件结果里不再有任何可以成功删除的 `~/.colima` 下条目。

### M3 开发者缓存修正

- **A3.1** 夹具含 `~/Library/pnpm/store` 与 `~/Library/pnpm/global` 时，只产出指向 `store` 的条目；`DeletionGuard` 拒绝 `~/Library/pnpm/global`。
- **A3.2** 夹具含 `~/go/pkg/mod/cache` 与 `~/go/pkg/mod/github.com/...` 时，产出一条路径为 `~/go/pkg/mod` 的条目，大小包含两部分。
- **A3.3** `go` 可用（模拟执行器）时清理调用 `go clean -modcache` 恰好一次；不可用时，含只读目录（权限 `0555`）的夹具能被完整删除。
- **A3.4** Cellar 夹具有版本 `1.9`、`1.10`、`2.0`，`opt/foo` 指向 `1.10` 时，候选是 `1.9` 和 `2.0`，不含 `1.10`。
- **A3.5** `opt/foo` 不存在时，公式 `foo` 不产出任何候选。
- **A3.6** 某个子扫描的目录无读权限时，`ScanResult.issues` 含一条原因为权限不足的记录，其余子扫描的条目照常返回。
- **A3.7** `scan --json` 输出里每个模块都有 `issues` 数组；A3.6 的情形下命令行标准错误包含该路径。
- **A3.8** `~/.pub-cache/bin` 与 `~/.pub-cache/global_packages` 不出现在候选里，且被 `DeletionGuard` 拒绝。
- **A3.9** `~/.cocoapods` 只产出 `repos` 一条。
- **A3.10** `~/.cache/uv` 存在时产出一条 `subcategory == "uv"` 的条目。

### M4 遍历性能

- **A4.0** 先用 release 构建在参考机器上重测本文“实测基线”的四行数据，并写回本文件。
- **A4.1** 改动前后，对同一棵合成目录树，每个目录的 `allocatedBytes` 与 `entryCount` 完全一致（含硬链接、符号链接、不可读子目录三种情况）。
- **A4.2** release 构建下，参考机器上仅 `dev-caches` 的热缓存扫描墙钟时间不超过同一批目录 `du -sk` 的 1.5 倍。
- **A4.3** release 构建下，合成目录树基准的快照构建用户态 CPU 时间比改动前下降至少 60%。
- **A4.4** 合成目录树基准的峰值常驻内存比改动前下降至少 50%，数值记入本文件。
- **A4.5** 默认记账模式的快照中 `identities` 只含目录路径；`residualPhysicalObjects` 模式的输出与改动前逐字段一致。
- **A4.6** 卸载残留相关的现有测试全部通过，不修改断言。
- **A4.7** 并发度 2、4、8 的基准结果记入本文件，并写明最终取值和理由。
- **A4.8** release 构建下，参考机器完整扫描（含新模块）的热缓存墙钟时间不超过 180 秒。

### M5 容器运行时

- **A5.1** 模拟执行器返回两个上下文的 `system df` 结果时，每个上下文按“可回收量大于 0”产出对应条目，大小与返回值一致。
- **A5.2** 某上下文命令失败时，产出一条 `runtime-stopped` 说明条目，不可选择；没有任何启动运行时的命令被调用。
- **A5.3** 清理“构建缓存”条目时，执行的命令恰好是带对应 `--context` 的 `docker builder prune -f`。
- **A5.4** “全部未使用镜像”与“已停止的容器”条目 `isBulkEligible` 为 `false`。
- **A5.5** 任何代码路径都不会产生含 `volume` 的 `docker` 清理命令。
- **A5.6** 只存在 `~/.colima`、不存在 Docker Desktop 目录时，`isAvailable()` 为 `true`。
- **A5.7** 在参考机器的 Colima 上实际清理一次构建缓存，清理前后 `datadisk` 的宿主机占用记入本文件；若需要 `fstrim` 才下降，流程中已包含该步骤。

### M6 AI 工具数据

- **A6.1** `~/.codex/worktrees/` 下三个夹具工作树产出三条条目；其中有未提交改动的那条带 `uncommitted-changes` 且不具备批量资格。
- **A6.2** `~/.codex/ops/` 下三个夹具目录产出三条带 `user-work` 的条目；`~/.codex/sessions/2026/10` 与 `2026/11` 产出两条带 `session-history` 的条目。
- **A6.6** A6.2 的条目 `isBulkEligible` 均为 `false`；`clean --ai-caches --yes --dry-run` 与 `clean --all --yes --dry-run` 的输出都不包含它们。
- **A6.7** 清理 A6.2 的条目时使用废纸篓模式，报告里计入“移入废纸篓大小”而不是“实际释放大小”。
- **A6.3** 清单里不再有 `~/.claude/.cache`；`~/.claude/projects/<名称>` 每个产出一条，清理方式为废纸篓。
- **A6.4** 删除一个 `models--org--name` 条目后，该目录整体不存在，`hub` 下没有指向已删除 `blobs` 的符号链接。
- **A6.5** `~/.claude` 根目录、`~/.claude/settings.json`、`~/.codex/config.toml` 均被 `DeletionGuard` 拒绝。

### 通用

- **G1** `swift build` 与 `swift test` 全部通过。
- **G2** 新增与修改的 Core 代码行覆盖率不低于 80%。
- **G3** 新增界面文字均为简体中文，并同步 `zh-Hans` 与 `en` 两份 `Localizable.strings`。
- **G4** 新增模型均为 `struct` 且符合 `Sendable`；没有新增对外部进程的直接调用，全部经过 `ShellExecutor`。
- **G5** `CLAUDE.md` 与 `README.md` 的模块列表、命令示例更新到位。
- **G6** 新增文件不超过 800 行，函数不超过 50 行。

## 实施顺序

| 里程碑 | 内容 | 依赖 | 说明 |
|---|---|---|---|
| M1 | 项目构建产物模块 | 无 | 对磁盘回收收益最大 |
| M2 | 大文件安全边界 | M1 的规则文件 | 目前唯一可能造成严重误删的地方 |
| M3 | 开发者缓存修正 | 无 | 其中 pnpm 路径是一行改动，可先单独提交 |
| M4 | 遍历性能 | 无 | 先做 A4.0 重测 |
| M5 | 容器运行时 | 无 | 需在真实 Colima 上验证 |
| M6 | AI 工具数据 | 无 | |

每个里程碑独立提交，按“先写失败的测试，再实现”的顺序进行。

## 已确认的决策（2026-12-06）

| 问题 | 结论 |
|---|---|
| 命令行清理项目构建产物的默认陈旧阈值 | 7 天 |
| Rust `incremental` 是否拆成独立条目 | 本轮就拆，父子条目并存 |
| `~/.codex/ops` 与 `~/.codex/sessions` | 按条目列出，只能在图形界面手动勾选，删除进废纸篓 |
| 项目构建产物的扫描范围 | 默认主目录，可在设置和命令行里改成指定目录 |
