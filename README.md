<p align="center">
  <img src="Brand/devclean-logo.svg" width="132" alt="DevClean logo">
</p>

<h1 align="center">DevClean</h1>

<p align="center">
  面向 macOS 开发者的本地磁盘清理与空间分析工具。
</p>

<p align="center">
  <strong>先扫描，再确认；了解每一项，再执行清理。</strong>
</p>

DevClean 帮助开发者找出 Xcode、模拟器、包管理器、Docker、AI 工具和应用缓存等常见空间占用来源。它同时提供 SwiftUI 桌面应用和命令行工具，扫描与删除逻辑共享同一套核心模块。

> 仓库和 CLI 目前仍使用 `MacCleaner` / `mac-cleaner` 作为内部名称；产品名称为 **DevClean**。

## 能做什么

- 扫描开发环境中常见的缓存、构建产物、日志、旧 SDK 与大文件。
- 在桌面端查看扫描结果、磁盘树、重复文件、应用残留、内存和进程信息。
- 在 CLI 中输出可脚本化的 JSON 扫描结果，或按模块、按预设方案清理。
- 对由文件系统路径执行的删除目标进行范围、受保护目录、符号链接和文件身份校验；
  iOS 模拟器清理则以严格的系统 identifier 和 `simctl` 状态验证为边界。
- 可选接入 DeepSeek，为已选项目或进程提供解释与风险建议；主界面的 AI 设置页可选择 DeepSeek V4 Flash 或 V4 Pro，并配置 HTTPS Base URL（默认 `https://api.deepseek.com`）；AI 不会自动选择、删除文件或结束进程。

## 扫描范围

| 模块 | 标识 | 典型内容 |
| --- | --- | --- |
| 开发者缓存 | `dev-caches` | Gradle、Maven、npm、Yarn、pnpm store、CocoaPods spec 仓库、Dart/Flutter pub、Cargo、Go 模块缓存与构建缓存、pip、uv、SwiftPM、Homebrew 下载缓存与旧版本 |
| iOS 模拟器 | `simulators` | CoreSimulator 运行时、设备数据和相关缓存 |
| Xcode | `xcode` | DerivedData、Archives、DeviceSupport |
| AI 工具缓存 | `ai-caches` | AI 编程助手和智能工具的本地缓存；Codex 工作树、工作产出（`~/.codex/ops`）、会话记录（按月）与归档会话，Claude Code 项目会话（`~/.claude/projects`），HuggingFace 模型（`~/.cache/huggingface/hub/models--*`）逐条列出 |
| 应用缓存 | `app-caches` | `~/Library/Caches` 中的应用缓存 |
| Docker | `docker` | Docker Desktop / Colima / OrbStack：按 docker 上下文统计构建缓存、悬空镜像、全部未使用镜像、已停止的容器（数据卷只展示）；Docker Desktop 缓存与日志 |
| 系统日志 | `system-logs` | 应用日志、诊断报告、崩溃日志 |
| Android SDK | `android-sdk` | 旧版 platforms、build-tools、NDK、system images 与 AVD |
| 项目构建产物 | `project-artifacts` | 项目内可重建目录：Rust/Maven `target`、`node_modules`、`.venv`、`.next`、`.dart_tool`、Gradle `build`/`.gradle`、`Pods`、SwiftPM `.build`；必须有同级清单文件等证据才识别，Rust 的 `incremental` 增量缓存（≥1 GB）另列子条目 |
| 大文件 | `large-files` | 主目录中的大文件；桌面端可选 100 / 200 / 500 MB / 1 GB 阈值（默认 100 MB） |

大文件模块跳过已识别的项目构建产物目录（交给项目构建产物模块），并把虚拟机磁盘（`vm-disk`）、数据库（`database`）、模型权重（`model-weights`）和主目录第一层隐藏目录下的工具状态（`tool-state`）单独标注（任意位置 HuggingFace 缓存 `hub/models--*`、`hub/datasets--*` 的 `blobs/` 与下载中的模型文件如 `*.safetensors.partial` 算模型权重，Android `system-images/` 与 `.avd/` 内的 `*.img` 算虚拟机磁盘）：这四类只能在桌面端逐项勾选，命令行 `clean --large-files --yes` 会跳过。`~/.colima`、`~/.lima`、`~/.orbstack`、`~/.cache/huggingface/hub` 下的大文件只展示、不可勾选，删除一律被拒绝，失败信息会指向负责的模块。

开发者缓存只列可重建的部分：pnpm 只列 `store`（`~/Library/pnpm` 里还有 pnpm 自身与全局包），`~/.pub-cache` 只列 `hosted`、`hosted-hashes`、`git`，`~/.cocoapods` 只列 `repos`。Go 模块缓存整目录一条（`go env GOMODCACHE`，没有 `go` 时为 `~/go/pkg/mod`），清理时优先调用 `go clean -modcache`。Homebrew 旧版本以 `<prefix>/opt/<公式>` 链接指向的版本为在用版本，其余版本才列为候选；链接缺失的公式不列。某个位置没有读取权限时，命令行在标准错误列出该路径（`--json` 的 `issues` 字段同样包含），桌面端在模块标题处显示“N 处未能读取”。

AI 工具数据按真实占用结构逐条列出：`~/.codex/worktrees/<名称>` 每个工作树一条（只剩名称文件的空壳不列），扫描时对其中的 git 检出执行只读的 `git --no-optional-locks status --porcelain`（15 秒时限），有未提交改动的标 `uncommitted-changes`，无法确认的标 `git-status-unknown`；清理时先对检出执行 `git worktree remove`（不带 `--force`），git 拒绝或找不到主仓库时整个目录移入废纸篓，并在报告里提示用 `git worktree prune` 清理主仓库记录。`~/.codex/ops/<任务>`（工作产出，显示名带修改日期）、`~/.codex/sessions/<年>/<月>`、`~/.codex/archived_sessions` 与 `~/.claude/projects/<项目>` 都是数据：删除进废纸篓，只能在桌面端逐项勾选，`clean --ai-caches`、`clean --all` 与内置方案都会跳过。HuggingFace 每个模型删除整个 `models--*` 目录（含 `blobs` 与 `snapshots`），不会留下失效的符号链接。`~/.claude`、`~/.codex` 根目录与其中的配置文件不在清理范围内。

项目构建产物默认扫描整个主目录（跳过 `~/Library`、废纸篓与主目录第一层隐藏目录），可在桌面端“设置 → 扫描目录”中改为指定目录，配置保存在 `~/Library/Application Support/MacCleaner/project-roots.json`；命令行用可重复的 `--project-root <绝对路径>` 覆盖本次运行。小于 10 MB 的命中不列出。清理为永久删除（内容可重建），删除前会重新核对识别证据。`clean --all` 与内置方案都不包含此模块，只能用 `--project-artifacts` 显式指定。

桌面应用还提供应用卸载及残留扫描、重复文件查找、磁盘可视化和活动监视器。点击“大文件清理”可选择扫描阈值；阈值越高，候选越少，扫描通常更快。扫描进行时，扫描页会流式展示已发现的候选（Top 50），排名随扫描进展持续更新。

## 环境要求

- macOS 14 或更高版本
- Xcode 16.4 或兼容 Swift 5.9 的工具链
- 如需重新生成 Xcode 项目： [XcodeGen](https://github.com/yonaskolb/XcodeGen)

为了获得完整扫描结果，建议给桌面应用授予“完全磁盘访问”权限。没有该权限时，DevClean 会跳过或报告无权读取的目录；它不会绕过 macOS 的权限控制。

## 快速开始

### 命令行

```bash
# 获取代码并进入项目目录
git clone https://github.com/aipojing/mac-cleaner.git
cd mac-cleaner

# 构建并查看帮助
swift build
swift run mac-cleaner --help

# 扫描全部可用模块
swift run mac-cleaner scan

# 只扫描指定模块
swift run mac-cleaner scan --modules dev-caches,xcode

# 输出 JSON，方便保存或交给脚本处理
swift run mac-cleaner scan --json > scan-results.json
```

清理前请先使用预览模式。`--dry-run` 会执行同样的扫描与安全校验，但不会删除任何文件。

```bash
# 预览开发者缓存的清理结果
swift run mac-cleaner clean --dev-caches --dry-run

# 查看内置清理方案，并预览“开发环境瘦身”方案
swift run mac-cleaner clean --list-profiles
swift run mac-cleaner clean --profile "开发环境瘦身" --dry-run

# 预览项目构建产物：默认只纳入 7 天以上无活动的项目
swift run mac-cleaner clean --project-artifacts --dry-run
# 调整陈旧阈值（0 表示全部）、Rust 只清 incremental、只看指定目录
swift run mac-cleaner clean --project-artifacts --stale-days 30 --incremental-only --project-root ~/code --dry-run

# 确认预览结果无误后，再执行实际清理
swift run mac-cleaner clean --dev-caches
```

`clean` 默认会要求确认。`--yes` 仅跳过确认提示，适合已审阅过的自动化场景；不要在第一次执行时与非预览清理一起使用。

### 桌面应用

仓库包含已生成的 `MacCleaner.xcodeproj`，可以直接在 Xcode 中打开并运行：

```bash
open MacCleaner.xcodeproj
```

修改 `project.yml` 后，重新生成项目：

```bash
xcodegen generate
open MacCleaner.xcodeproj
```

## 清理安全

清理工具的重点不只是“找得多”，更是“删得准”。DevClean 的清理流程遵循以下原则：

1. **显式选择**：CLI 不会在未指定模块时执行清理；桌面端也会在执行前展示确认界面。
2. **先预览**：使用 `--dry-run` 查看候选与预计影响，再决定是否执行。
3. **文件路径范围校验**：由 `Deleter` / `AppUninstaller` 执行的 filesystem-path cleanup
   具有模块固定的允许根；超出范围的路径会被拒绝。
4. **文件路径保护**：上述文件系统删除会拒绝系统目录、用户主目录、受保护子树及根/最终
   符号链接，并比较扫描与执行时的 device、inode 和对象类型。
5. **文件路径身份隔离**：上述 non-dry 删除会把目标排他地隔离到同父目录的随机私有 stage，
   复核后才永久删除或移入废纸篓。
6. **模拟器命令验证**：iOS 模拟器不经过 `DeletionGuard` 或 stage；它严格解析 UDID / runtime
   identifier，并在 `simctl delete` 前后读取 authoritative `simctl` 状态。只有命令成功且对应
   identifier 已消失才报告为 verified。
7. **容器运行时只走 docker 命令**：扫描对每个 `docker context` 只执行只读的
   `docker --context <名称> system df`，从不启动运行时；上下文无法连接时显示“未运行”说明条目并记入扫描问题；
   docker 15 秒内无响应（daemon 卡住）时只跳过该上下文并记为 `timed-out` 扫描问题。“构建缓存”的显示值是
   `system df` 的全部可回收量，而 `builder prune -f` 只清理悬空缓存，实际释放以 docker 输出为准、可能更小。
   清理只执行 `docker --context <名称> builder prune -f`、`image prune -f`、`image prune -a -f`、
   `container prune -f` 四种命令，任何代码路径都不会删除数据卷；“全部未使用镜像”和“已停止的容器”
   只能在图形界面逐项勾选。Colima 清理后会测量虚拟机磁盘文件的宿主机占用，没有下降时在该 profile
   内执行一次 `fstrim -a` 并报告前后数值。Docker Desktop 磁盘镜像（`Docker.raw`）只作说明、不可勾选；
   Docker 常规缓存、日志与 buildx 路径才进入文件路径删除链。
8. **AI 无删除权限**：AI 只提供分析、解释和建议，不参与删除策略或执行。

部分类型的清理会移入废纸篓，另一些缓存和构建产物会按模块策略直接移除。因此，预览结果是实际清理前不可省略的一步。

文件路径删除机制用于防止陈旧扫描结果、同名替换和普通并发写入导致删错对象，但不宣称
能够对抗完全控制当前本地账户、调试本进程，或能枚举私有目录并赢得最后一条文件系统指令
窗口的恶意进程。它不应被套用为 `simctl` 命令对象的 inode 级保证。完整的对象绑定、命令
验证、回滚、恢复路径、报告语义和测试边界见
[安全删除不变量](docs/security/secure-deletion-invariants.md)。

## 常用命令

| 目的 | 命令 |
| --- | --- |
| 交互式运行 | `swift run mac-cleaner` |
| 查看可用模块 | `swift run mac-cleaner list` |
| 列出可用模块（JSON） | `swift run mac-cleaner list --json` |
| 扫描全部模块 | `swift run mac-cleaner scan` |
| 扫描指定模块 | `swift run mac-cleaner scan --modules dev-caches,simulators,xcode` |
| 扫描项目构建产物（指定目录） | `swift run mac-cleaner scan --modules project-artifacts --project-root ~/code` |
| 预览项目构建产物清理 | `swift run mac-cleaner clean --project-artifacts --dry-run` |
| 预览所有可清理候选 | `swift run mac-cleaner clean --all --dry-run` |
| 按方案预览 | `swift run mac-cleaner clean --profile "日志清理" --dry-run` |
| 运行测试 | `swift test` |

## 项目结构

```text
Sources/
├── MacCleanerCore/  # 共享模型、扫描模块、删除策略与服务
├── MacCleanerCLI/   # ArgumentParser 命令和终端交互组件
└── MacCleanerApp/   # SwiftUI 桌面应用

Tests/
├── MacCleanerTests/     # Core 与 CLI 的 Swift Testing 测试
└── MacCleanerAppTests/  # 桌面端视图模型测试

project.yml              # XcodeGen 的项目定义
Package.swift             # Swift Package 定义
```

核心逻辑位于 `MacCleanerCore`，因此 CLI 与桌面应用使用相同的扫描、过滤和删除护栏。测试采用 Swift Testing（`@Suite`、`@Test`、`#expect`）。

## 开发

```bash
swift build
swift test
```

`swift test` 只覆盖 `Tests/MacCleanerTests`（Core 与 CLI）；`Tests/MacCleanerAppTests` 不在 SwiftPM 测试目标内，CI 或完整验证需要额外运行 `xcodebuild test -project MacCleaner.xcodeproj -scheme MacCleanerApp -destination 'platform=macOS'`。

### 性能基准

```bash
# 默认搜索基准（等同于 --suite search）
swift run -c release MacCleanerBenchmarks

# 共享目录遍历基准
swift run -c release MacCleanerBenchmarks --suite traversal

# Applications 单次扫描与内存切换基准
swift run -c release MacCleanerBenchmarks --suite applications
```

`search` 衡量生产 `ResultSearchIndex` 的单次会话内存生命周期：以固定 seed 创建并规范化 10,000 个
合成文档，完成一次 versioned full replace，再为固定 1,000 个文档登记 per-ID revision token 并执行
一次 AI facts batch upsert；5 轮预热后，通过 actor 对同一组 20 个查询运行两轮，第二轮用于 p50/p95。
该 suite 不读取文件系统、网络或 AI，也不建立或声称存在持久目录索引，进程结束后索引随会话释放。

搜索基准只有在 p95 不超过 100 ms、两轮 ID 顺序完全稳定、full build 恰为 1、1,000 个更新全部接受、
query 期间文档规范化增量为 0 时才返回成功。`build_ms` 与 `batch_upsert_ms` 是硬件相关的观测值，
不设跨机器绝对阈值。100 ms 是本产品的交互响应门槛；此内部合成 benchmark 不代表对 CleanMyMac
或其他产品做过实机性能对等测试。

一次 Release 输出示例（时间值会随机器和运行状态变化）：

```json
{"suite":"search","documents":10000,"queries":20,"build_ms":66.775,"batch_upsert_ms":11.077,"p50_ms":19.073,"p95_ms":29.446,"stable_order":true,"full_builds":1,"batch_upserts":1,"accepted_upsert_documents":1000,"normalizations_during_queries":0,"total_document_normalizations":11000,"query_calls_during_measured_rounds":40}
```

`traversal` 会在临时目录生成八个模块重复命中两个扫描根的合成场景，对比逐路径 FTS 与单次扫描共享快照。当前固定 fixture 要求 legacy 严格为 16 个 FTS job、shared 严格为 2 个，且每个目录的测量值必须大于 0。命令只有在大小结果稳定、FTS 入口至少减少 50%、峰值并发不超过 2，并且取消后执行器的运行中/排队任务都归零时才以状态码 0 退出。输出为单行 JSON，便于 CI 采集；基准不会读取真实用户主目录，也不会建立持久化文件索引。

`applications` 使用固定 seed 构造 200 个临时 app bundle，以及映射到 14 个临时标准根的 5,000 个残留候选（其中 250 个为 Launch plist）。浅层目录项和 plist 内容保存在确定性的内存文件系统中，37 个匹配目录仍由隔离的 `TraversalSnapshotStore` 对临时目录执行真实 FTS；不会读取真实 `/Applications`、`/Library` 或用户主目录，也不会执行卸载或清理。计时从生产 `ApplicationCatalogStore` 开始，到生产 `ResidualDiscoverySnapshotBuilder` 完成；fixture 构造不计入，另行报告首个应用发布和扫描后 200 次纯内存切换的 p95。

该 suite 在所有机器上都会检查结果稳定、14 个根各枚举一次、250 个 plist 各读取一次、37 个 FTS 入口、200 个应用和全部未知候选未丢失，并确认扫描后切换不新增枚举或 FTS。默认仅报告时间；在固定基准机设置 `MAC_CLEANER_FIXED_BENCHMARK=1` 后，额外要求首个应用不超过 200 ms、完整扫描不超过 2,000 ms、切换 p95 不超过 16 ms。输出为单行 JSON，便于 CI 采集。

新增清理规则时，请优先在 `MacCleanerCore` 中实现模块逻辑，并为扫描范围、过滤逻辑和删除边界补充确定性的测试。涉及真实删除时，先以 `--dry-run` 验证实际候选路径。

## 隐私

基础扫描和清理均在本机进行。若主动配置 DeepSeek API Key 并同意隐私说明，AI 分析会发送已选项目的路径、大小、时间、类型与来源标签，或已选进程的基本运行信息；不会发送文件内容、环境变量或完整命令行。API Key 保存在当前 Mac 的应用偏好中，不会写入 macOS 钥匙串，因此不会触发钥匙串授权；也请勿将本机账户交给不受信任的人使用。

## 许可证

本仓库当前尚未声明开源许可证。使用、分发或基于本项目进行二次开发前，请先与仓库维护者确认授权范围。
