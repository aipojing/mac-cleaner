# Cleanup Task 6 Report — 安全不变量与最终验证

## 结果

- Round 1 文档审查后，README 与安全不变量已把 `DeletionGuard → stage` 契约明确限定为
  `Deleter` / `AppUninstaller` 的 filesystem-path deletion targets。iOS 模拟器现单列为严格
  UDID/runtime identifier + 删除前后 authoritative `simctl` 状态验证；Docker disk-image
  现单列为 dry-run preview、non-dry 人工处理失败。没有修改生产代码。
- README 新增安全删除概览与完整不变量文档链接，同时明确同 UID / 调试进程威胁边界，
  没有声称随机私有目录构成权限边界。
- 新增 `docs/security/secure-deletion-invariants.md`，记录 guard 身份绑定、stage/quarantine、
  exclusive rename、fd-relative permanent recursion、symlink、rollback/recovery、dry-run、报告
  事实、权限边界、Core 删除 API 例外和测试安全契约。
- README 原有“API Key 保存在应用偏好、不写入 macOS 钥匙串”说明保持不变。
- `ApplicationCachesTrashTests` 不再访问真实 `~/Library/Caches` 或 `~/.Trash`；测试改用
  唯一 `TemporaryHome` 与 recording fake executor，精确断言 `.trash`，并证明 fake 不修改
  fixture。
- `ApplicationCachesModule` 只新增 internal `Deleter` 注入 initializer；public initializer
  的签名与策略保持不变，仍构造真实默认 `Deleter()`，外部调用者没有新增策略绕过入口。
- non-dry 审计同时发现 Duplicate registry 测试曾经调用真实 Trash。其现有 deleter 注入
  改为 test-only fake：只允许 canonical UUID temp root 的后代并用直接 temp remove 模拟路径
  消失，不调用 Foundation Trash。
- `DeletionGuard` 的旧注释从“fd 方案未实现”更正为当前生产链路事实；没有修改执行行为。

## TDD 与安全门禁

### ApplicationCachesTrashTests RED → GREEN

RED：先删除测试中的真实 Home/Trash 建立、清理与默认生产 module 调用，改写为 wished-for
internal `deleter` seam。运行：

```text
swift test --filter ApplicationCachesTrashTests
```

确定性编译失败：`extra argument 'deleter' in call`。

GREEN：`ApplicationCachesModule` public initializer 委托给 internal initializer，前者固定传入
真实 `Deleter()`；测试通过 internal seam 注入 temp-root policy + recording executor。首次运行
只暴露 macOS `/var` → `/private/var` 规范路径断言差异，改为通过 identity provider 计算
canonical path 后：2 tests / 1 suite PASS。

### 其余 non-dry 测试审计

在运行任何无筛选 suite 前，使用 `dryRun: false`、`useTrash: true`、`.trash` mode、
`SecureDeletionExecutor`、`removeItem`、`trashItem`、Home/`.Trash`、`/Applications` 与
`/Library` 等模式逐文件核对：

- **真实 permanent / POSIX 删除**：`SecureDeletionExecutorTests`、`DeleterTests`、
  `DeletionRaceIntegrationTests` 与 POSIX adapter tests 只操作
  `temporaryDirectory` / `NSTemporaryDirectory()` 下 UUID 唯一根；不存在宽泛 teardown。
- **fake trash / executor**：ApplicationCaches fake 不改磁盘；Duplicate fake 只删除其
  canonical UUID temp root 内对象；Deleter trash 契约与 AppUninstallerService 使用 recording
  fake；ApplicationScanSnapshot fake 只删除其 `TemporaryHome`；executor 自身所有 `.trash`
  tests 都显式注入 handler，只在 UUID temp stage 内 remove、抛错或不操作。
- **mock simctl**：`IOSSimulatorsModuleTests` 与 `ModuleSemanticTests` 的所有 non-dry simctl
  场景都注入 `MockShellExecutor`，不启动真实 `xcrun simctl delete`。
- **非执行命中**：`CLICleanCommandTests` 的 `dryRun: false` 只是纯 report facts；
  `/Applications` 与 `/Library` 字符串是模型/匹配 fixture 或 guard 拒绝输入，不是写目标。
- Tests 中没有 `FileManager.trashItem`、`NSHomeDirectory()`、
  `homeDirectoryForCurrentUser` 或旧 `devclean-trash-policy-test-*`。唯一 `.Trash` 是
  DiskTreeBuilder UUID temp fixture 中验证遍历跳过的本地目录。

Duplicate 安全化后定向运行 `swift test --filter DuplicateFilesCleanGuardTests`：
6 tests / 1 suite PASS。至此才开放无筛选测试。

## 安全执行器稳定性

运行：

```text
for run_index in {1..10}; do
  swift test --filter SecureDeletionExecutorTests
done
```

10/10 轮 PASS；每轮 35 tests / 1 suite，单轮约 0.056–0.060 秒，无竞态 flaky。
最初准备的临时日志清理 wrapper 被工具在执行前拒绝（禁止 `rm -f` 风格命令），随后改用
直接 pipe 摘要；没有因此跳过或缩减任何一轮测试。

## XcodeGen

`xcodegen generate` 成功。生成器把本地 Swift package 的 display name/UUID 从
`mac-cleaner` 改为当前 worktree 目录名 `fast-application-scanning-hardening`（2 insertions /
2 deletions）；`project.yml` 无变化，source membership 也无变化。该 diff 是不可移植的本机
worktree label 噪声，已仅反向恢复这 4 行。最终 `MacCleaner.xcodeproj` 与 `project.yml`
均无 diff，未提交环境相关生成结果。

## Fresh verification

- `swift test --filter ApplicationCachesTrashTests`：2 tests / 1 suite，PASS。
- `swift test --filter DuplicateFilesCleanGuardTests`：6 tests / 1 suite，PASS。
- `SecureDeletionExecutorTests` 连续 10 轮：每轮 35 tests / 1 suite，10/10 PASS。
- `swift build`：PASS。
- 无筛选 `swift test`（仅在安全门禁后运行）：604 tests / 88 suites，PASS。
- `xcodebuild test -project MacCleaner.xcodeproj -scheme MacCleanerApp -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO`：81 tests / 16 suites，PASS。
- `swift run mac-cleaner clean --dry-run --dev-caches --yes`：exit 0；31 项候选、
  `预计可处理: 61.3 GB`、成功 31 / 失败 0，并明确输出“以上操作未实际执行”。
- `git diff --check` 与 staged diff-check：PASS。

## Core 删除 API 对账

`rg -n "removeItem\\(|trashItem\\(" Sources/MacCleanerCore` 共 4 项：

1. `AIAssessmentCache.swift:68` 删除 actor 自己配置、管理的 cache file。
2. `AIAssessmentCache.swift:93` 删除同一 cache path 派生的旧 `.corrupt` 文件。
3. `SecureDeletionExecutor.swift:267` 调用注入的 `trashItem(stagedURL)`；来源为已绑定 stage。
4. `SecureDeletionExecutor.swift:983` 生产默认 handler 调用 Foundation Trash。

前两项是 AI assessment cache 生命周期，不是用户选择的清理路径；后两项是同一 staged Trash
链路。cleanup/delete pipeline 中没有其他直接 `FileManager.removeItem`。

`rg -n "unlinkat\\(" Sources/MacCleanerCore` 只有
`POSIXSecureDeletionFileSystem.swift:96` 一项；永久删除通过该 fd-relative adapter 处理
quarantine 下的绑定名称。

## 范围与安全声明

未修改 Keychain/API-key 行为、扫描/搜索、allow roots、module failure UX 或安全删除状态机。
除唯一 internal ApplicationCaches deleter seam 和测试安全化外，生产变更仅为文档/注释。
未在真实 home、`/Applications`、`/Library` 或 `~/.Trash` 做 non-dry-run 操作；唯一真实
home 命令严格带 `--dry-run`。

Round 1 修复只改 README、安全不变量与本报告；filesystem-path 的 same-UID/final-window
限制和 README 的 API Key/preferences wording 均保持不变。修复后文档 grep、`swift build`
与 `git diff --check` 均为 PASS。
