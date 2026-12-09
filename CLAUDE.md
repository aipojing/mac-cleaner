# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

macOS 磁盘清理工具（中文 UI），提供 **SwiftUI 桌面应用** 和 **CLI** 两个入口。扫描开发者缓存、Xcode 产物、iOS 模拟器、AI 工具缓存、应用缓存、项目构建产物和大文件，列出候选后由用户选择并执行删除。

## Build & Test Commands

```bash
swift build                      # Build all targets (CLI + App)
swift run mac-cleaner            # Run CLI (interactive mode)
swift run mac-cleaner scan       # Scan all modules
swift run mac-cleaner scan --json  # JSON output
swift run mac-cleaner clean --dry-run --all --yes  # Preview cleanup (excludes large-files / project-artifacts)
swift run mac-cleaner scan --modules project-artifacts --project-root ~/code  # Project build artifacts
swift run mac-cleaner clean --project-artifacts --stale-days 7 --incremental-only --dry-run
swift test                       # Run all Swift Testing suites
swift test --filter CleaningProfileTests  # Run a single test suite
swift test --enable-code-coverage   # Tests with coverage
```

SwiftUI App 需通过 Xcode 打开项目后 Cmd+R 运行（需配置 entitlements 和 code signing）。

## Architecture

**Three targets** sharing `MacCleanerCore`:

```
MacCleanerCore (library)    ← 纯 Foundation，无 UI 框架依赖
├── MacCleanerCLI (executable) ← ArgumentParser + TUI
└── MacCleanerApp (executable) ← SwiftUI 桌面应用
```

### Core Layer (`Sources/MacCleanerCore/`)

`CleanerModule` 协议是核心抽象 — 每个清理类别实现 `scan()` → `ScanResult` 和 `clean(items:dryRun:)` → `CleanupReport`。模块通过 `ModuleRegistry` 注册，用 `ModuleIdentifier` 枚举标识（raw value 如 `"dev-caches"`, `"simulators"` 用于 CLI）。

**选择与说明**: 没有 `RiskLevel`，也没有按 `.destructive` 做二次确认。能否勾选、能否进入批量清理由 `CleanupSelectionPolicy` 决定。风险文字来自用户主动发起的 AI 分析（`AIRiskLevel`），不会因此自动勾选。

**Services**: `DiskScanner`（文件系统遍历）、`Deleter`（删除，支持 trash/永久，删除后验证）、`ProcessRunner`（异步 shell 执行，任务取消时终止子进程并立即返回；`UnavailableShellExecutor` 供隔离运行把命令一律视为不可用；`TimeoutShellExecutor` 给只读扫描命令加时限，超时抛 `ShellCommandTimeoutError` 且不等待被包装的调用，prune/clean 类命令不加短时限）、`ExclusionManager`（排除规则持久化与过滤）、`PermissionDiagnostic`（FDA/目录权限探测）。

**删除验证**: `CleanupReport` 跟踪 `expectedSize`/`actualFreed` 差异，`FailedItem` 按 `FailureReason`（permissionDenied/fileInUse/notFound/diskFull/unknown）分类。`Deleter` 删除前检查文件存在性，删除后 stat 确认。

**排除规则**: `ExclusionRule` 支持路径 glob、最近 N 天、最小大小、永久保留四种类型，持久化到 `~/Library/Application Support/MacCleaner/exclusions.json`。解码失败时原文件改名为 `exclusions.json.corrupt-<时间戳>`，管理器进入不可用状态：扫描照常，App 与 CLI 的清理入口拒绝执行并提示备份位置。`permanentKeep` 和精确路径规则同时排除被保护路径的祖先目录。模块范围按条目的 `sourceModules` 判断。清理前再复核一次，命中的条目记为失败（“命中排除规则”）且不删除。定时扫描只扫描、不删除。

**重复文件**: `DuplicateFilesModule` 按逻辑大小分桶后再做抽样和全量哈希。遍历时跳过 `st_flags` 含 `SF_DATALESS` 的文件，不读取内容；跳过数量写入一条 `ScanIssue`（“N 个未下载到本机的 iCloud 文件未参与比较”）。指定目录策略只匹配目录本身或其子路径（`path == dir || path.hasPrefix(dir + "/")`）。目录为空时不生成删除计划并弹出目录选择；某一组里没有文件位于该目录时，该组没有待删项。

**大文件安全边界**: `LargeFileScannerModule` 与 `DiskScanner.largeFiles(under:)` 遍历时用 `ProjectArtifactRules` 跳过构建产物目录。`LargeFileClassifier` 输出 `vm-disk`/`database`/`model-weights`/`tool-state` 四类标签（任意位置 `hub/models--`/`hub/datasets--` 下 `blobs/` 内的文件与“模型扩展名 + `.partial`/`.incomplete`/`.part`”为 `model-weights`；`system-images/` 之下或 `.avd/` 内的 `*.img` 为 `vm-disk`），`CleanupSelectionPolicy.isBulkEligible` 对其返回 false。`LargeFileProtection` 定义受保护子树（`~/.colima`、`~/.lima`、`~/.orbstack`、`~/.cache/huggingface/hub`），`DeletionPolicyCatalog` 只对 `largeFiles` 加入，`Deleter` 拒绝时的失败信息指向负责模块；App 对这些条目禁用勾选。大文件扫描记录修改时间与逻辑大小，`CandidateMerger` 保留该指纹；指纹缺失或扫描后内容变化时 `Deleter` 拒绝删除。

**开发者缓存**: `DeveloperCachesModule` 以子扫描并行（`SubscanSupport`，`XcodeModule` 同样使用）：非取消错误、无读权限目录（共享遍历返回 `completed == false` 而非抛错）和不可读的列目录位置写入 `ScanResult.issues`，取消照常传播。pnpm 只列 `store`，pub 只列 `hosted`/`hosted-hashes`/`git`，CocoaPods 只列 `repos`，另含 `~/.cache/uv`；删除允许根同步收紧。`GoModuleCache`：路径取 `go env GOMODCACHE`（不可用时 `~/go/pkg/mod`），整目录一条（标签 `go-module-cache`），清理优先 `go clean -modcache`（GOMODCACHE 与条目不一致时拒绝），否则 `OwnerWritePermission` 递归补属主写权限后走 `Deleter`。模块注入 `ShellExecutor`；以替代 home 构造且未注入时按命令不可用处理。`HomebrewOldVersions` 以 `<prefix>/opt/<formula>` 链接解析出的版本为在用版本，链接缺失或无法解析的公式不产出候选（纯文件系统，不调用 `brew`）。

**容器运行时**: `DockerModule` 在 Docker Desktop 文件条目之外，用 `ContainerRuntimeScanner` 对每个 `docker context`（`context ls --format json`，同一端点只取一个）处理。只有端点以 `unix://` 开头的上下文才执行只读的 `system df --format json`；`ssh://`、`tcp://` 与空端点只产出带 `informational` 的说明条目（显示名注明“远程上下文，不在此清理”），不执行其他 docker 命令。可清理条目带 `docker-endpoint=` 标签，`ContainerRuntimeCleaner` 执行前再次校验，非本机 unix 端点直接拒绝。本机上下文执行 `system df --format json`（镜像有可回收量时再用 `system df -v` 统计悬空镜像），产出无文件身份的虚拟条目，路径 `docker-context:<上下文>/<动作>`（`standardizingPath` 的不动点；悬空镜像挂在 `unused-images/` 下并带 `sub-artifact`），动作与命令唯一来源是 `ContainerPruneAction`（`builder prune -f` / `image prune -f` / `image prune -a -f` / `container prune -f`，从不涉及数据卷）。数据卷、无法连接的上下文（`runtime-stopped`，同时写入 `ScanIssue.runtimeUnavailable`）与 Docker Desktop 虚拟磁盘带 `informational` 标签，`CleanupSelectionPolicy.isSelectable` 为 false。`ContainerRuntimeCleaner` 执行清理，Colima 上下文（`colima-profile=` 标签）清理后测量 `~/.colima/_lima/_disks/<实例>/datadisk` 的分配大小，未下降时执行 `colima ssh --profile <p> -- sudo fstrim -a`，结果写入 `CleanupReport.notes`。扫描类 docker 命令有 15 秒时限（`DockerModule.scanCommandTimeout`），超时记 `ScanIssue.timedOut` 只跳过该上下文；构建缓存条目显示名注明实际释放以 docker 输出为准（`builder prune -f` 只清悬空缓存）。docker / colima 路径由 `ContainerToolLocating` 定位；以替代 home 构造且未注入时视为未安装。`isAvailable`：docker 可执行或存在 `~/.colima`、`~/.orbstack`、Docker Desktop 容器目录。

**AI 工具数据**: `AIToolCachesModule` 除 manifest 整目录条目外，用 `AIToolDataScanner` 按 `AIToolDataLayout` 的路径形状逐条列出：`~/.codex/worktrees/<名称>`（空壳跳过；`CodexWorktreeStatusChecker` 对其中检出执行 `git --no-optional-locks -C <检出> status --porcelain --ignored`，15 秒时限，有改动标 `uncommitted-changes`，失败/超时标 `git-status-unknown` 并记 issue）、`~/.codex/ops/<任务>`（`user-work`，显示名带修改日期）、`~/.codex/sessions/<年>/<月>`、`~/.codex/archived_sessions`、`~/.claude/projects/<项目>`（`session-history`）、`~/.cache/huggingface/hub/models--*`（`model-cache`）；`~/.cache/codex-runtimes` 是 manifest 缓存路径，`~/.claude/.cache` 已移除。`AIToolDataTags.restricted` 中任一标签使 `isBulkEligible` 为 false。manifest 的 `dataPaths`（含配置、登录态或模型的整目录，包括 `~/.ollama`、`~/.copilot`、`~/.lingma`、`~/.cache/lm-studio`）带 `tool-data`，因此不进入批量清理。清理全部进废纸篓：先按 manifest 精确路径或 `AIToolDataLayout.kind(of:)` 重新校验（否则 `unsafeTarget`），容器目录本身是该模块的受保护精确路径；工作树由 `CodexWorktreeCleaner` 先经 `Deleter` 试运行校验。清理前再执行 `git status --porcelain --ignored`；输出含 `!!` 时不调用 `git worktree remove`，整目录移入废纸篓，并在 `CleanupReport.notes` 里说明原因和 `git worktree prune`。没有被忽略文件时仍执行 `git --git-dir <公共目录> worktree remove <检出>`（不带 `--force`），失败或主仓库不可定位时整目录进废纸篓并写说明。以替代 home 构造且未注入 shell 时 git 按不可用处理。

**删除策略与 home**: 各模块的 `clean` 都用 `Deleter(policyCatalog: DeletionPolicyCatalog(home: home, …))` 按自身 home 生成策略（Android 同时传入注入的环境变量），`MAC_CLEANER_HOME` 隔离运行可以清理夹具条目。

**清理方案**: `CleaningProfile` 只筛选模块，不按风险过滤条目。内置 3 个方案：开发环境瘦身、发版前清理、日志清理。`ProfileManager` 持久化用户自定义方案。CLI 支持 `--profile` 参数。

**定时扫描**: `ScheduledScanService` 只做后台周期扫描。低空间判断在菜单栏每 5 分钟的磁盘监控里，同一次低空间只通知一次；设置页可改开关、周期、阈值和是否通知。菜单栏「查看」直接打开 24 小时内的后台结果，更旧则提示重扫。`MenuBarViewModel` 展示可用空间。应用启动时 `ApplicationLaunch` 调用 `start()`，菜单栏弹窗出现时再调用一次；`start()` 幂等。

**项目构建产物**: `ProjectArtifactsModule`（`project-artifacts`）按 `ProjectArtifactRules`（目录名 + 同级清单/内部标记证据）识别 `target`、`node_modules`、`.venv` 等可重建目录；`ProjectArtifactDiscovery` 每个扫描根一次 fts，命中即 `FTS_SKIP`。扫描根由 `ProjectRootStore`（`project-roots.json`，默认主目录）提供，CLI `--project-root` 覆盖本次运行，非法根记入 `ScanResult.issues`。Rust `incremental` 以带 `sub-artifact` 标签的子条目与父 `target` 并存，覆盖规则集中在 `CandidateCoverage`（合并、统计、清理三处共用）。`CleanableItem.lastActivityDate` 供 `clean --stale-days` 筛选（`ProjectArtifactSelection`）。`--all` 与内置方案不包含本模块；删除为永久删除，删除前重新匹配规则，允许根等于生效扫描根。

**用户规则包**: 源码里没有 `RulesProvider`，也不从 `~/.config/maccleaner/rules.d` 加载规则。用户能持久化的是上面的排除规则。

**API Key**: 生产环境的 `AppEnvironment.production()` 使用 `KeychainAPIKeyStore`。`APIKeyLegacyMigration` 在启动时把偏好里的旧 Key 写入钥匙串并删除明文；写入失败则保留旧值，下次再试。钥匙串里已有 Key 时不覆盖，只删除明文副本。`UserDefaultsAPIKeyStore` 仍留给明确不使用钥匙串的调用方。

### CLI Layer (`Sources/MacCleanerCLI/`)

三个子命令（`scan`, `clean`, `list`；`MAC_CLEANER_HOME` 对 `scan`/`clean` 生效）+ 默认 `InteractiveCommand`（TUI 箭头键选择列表）。`clean --yes` 仍打印每条路径、大小和去向，只跳过确认提问；`--yes --dry-run` 的预览文本与不带 `--yes` 的试运行相同。多模块清理由 `ModuleCleanupBatch` 按 `ModuleIdentifier.allCases` 执行；单个模块抛错时该模块条目记为失败并继续。任一条目失败时逐条打印路径、原因分类和具体错误，`clean` 在汇总后以非零退出码结束。用户中断返回 130。没有失败的清理和试运行仍返回 0。TUI 组件：`ANSIStyle`、`SelectionList`、`TableRenderer`、`ProgressBar`、`ConfirmationPrompt`。

### App Layer (`Sources/MacCleanerApp/`)

SwiftUI macOS 14+ 应用，使用 `@Observable` ViewModels：
- **ScanViewModel**: 状态机 idle → scanning → done/failed
- **ResultsViewModel**: 管理选择状态。没有按风险等级弹出的二次确认。`scanIssues(for:)` 供模块标题显示“N 处未能读取”。搜索或筛选激活时，全选、取消全选和模块全选只改当前可见条目，按钮文案为“全选当前结果（N）”。结果页支持 Command-F 聚焦搜索、空格切换当前行、Command-A 全选当前可见的可批量条目。
- **CleanupViewModel**: 删除进度和结果。单个模块抛错或找不到模块时，该模块条目记为失败并继续，最后进入完成态并写一次历史；`.failed` 不用于中途失败。

App 流程: FDA 权限检查 → 首页固定扫描全部标准模块（没有模块勾选）→ 扫描 → 结果展示（sidebar + detail）→ 确认 → 执行删除。

## Key Conventions

- 所有 UI 字符串使用简体中文
- Models 是不可变值类型（`struct`），`Sendable` 协议
- `ShellExecutor` 协议抽象 shell 命令，测试中注入 `MockShellExecutor`
- 测试使用 Swift Testing 框架（`import Testing`, `@Test`, `#expect`）
- macOS 14+ 最低版本，App Sandbox 启用（需用户开启完全磁盘访问）

## Xcode 项目配置

App 的 entitlements 和 Info.plist 在 `MacCleanerApp/` 目录。需在 Xcode 中：
1. 创建 macOS App target，添加本地 SPM 包
2. 链接 `MacCleanerCore` library
3. 配置 code signing 和 sandbox entitlements
