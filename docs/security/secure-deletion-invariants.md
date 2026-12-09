# 安全删除与命令清理不变量

本文首先描述 DevClean 对由 `Deleter` / `AppUninstaller` 执行的 filesystem-path deletion
targets 采用的对象绑定、隔离、删除、回滚与报告契约，再单列不属于该链路的 iOS 模拟器
命令清理和 Docker 磁盘镜像提示行为，以及这些契约明确不覆盖的威胁。文件路径实现入口位于
`DeletionGuard`、`Deleter`、`SecureDeletionExecutor` 和
`POSIXSecureDeletionFileSystem`。

文件系统路径删除链路为：

```text
用户选择 / CLI 参数
  → filesystem-path 模块固定策略与允许根
  → DeletionGuard 绑定目标身份
  → SecureDeletionExecutor 排他隔离到私有 stage
  → permanent: 私有 quarantine + fd-relative unlinkat
    或 trash: 只把 staged path 交给 Foundation Trash
```

该流程图不适用于 `IOSSimulatorsModule` 的 `simctl` 命令对象，也不适用于产品不会直接删除的
Docker disk-image。两者的真实契约见第 5 节。

## 1. 文件路径权限与目标绑定

- 进入 `Deleter` / `AppUninstaller` 的 filesystem-path 模块先应用自身的固定选择、
  ownership/association 与内容策略；这些规则只能缩小候选，
  不能添加 `DeletionPolicyCatalog` 允许根以外的删除权限。
- 每个进入上述文件路径删除链的候选必须通过一次 `DeletionGuard`。成功结果携带：解析后的
  canonical parent、从原始输入取得且已验证为单一安全组件的 no-follow final component，
  以及当前对象的 device、inode、kind identity。缺少扫描 identity、身份变化、越界、
  受保护路径或 symlink 均 fail closed。
- 对内容漂移敏感的模块还携带扫描时的 mtime（纳秒）与 logical size fingerprint；
  不完整 fingerprint 不会被伪装成强校验。
- AI 结论、清理规则、应用 ownership/association、CLI `--yes` 和 SwiftUI 选择状态都不能
  修改文件路径允许根，也不能绕过 guard 或 executor。`--yes` 只跳过交互确认。

## 2. Stage 隔离

- non-dry 执行先打开 canonical parent directory fd，再以 no-follow 的 parent-relative
  `fstatat` 重验 identity；存在 enforcing fingerprint 时也在此重验。
- executor 在同一父目录用随机名排他创建 mode `0700` 的
  `.mac-cleaner-stage-<UUID>`。它记录 parent-relative identity，使用 `O_NOFOLLOW` 打开，
  并比较目录 fd identity 与父目录下 identity；任一步无法证明绑定都失败关闭。
- 目标通过 `renameatx_np(..., RENAME_EXCL)` 排他移入已绑定 stage 之前，先在该 stage 内写入清单文件，
  记录原始路径、时间和进程号。stage 清理时先 unlink 清单再移除目录。发布恢复包时保留清单。
  随后再次比较 staged identity 与可选 fingerprint。排他 rename 不覆盖并发占位对象。
- 初始或 staged 检查失败不会继续清理另一个对象。目标一旦进入 stage，原始路径不再作为
  删除来源；它只可能在回滚时作为排他、不覆盖的恢复目标。

## 3. 永久删除的对象隔离

- permanent 模式在 stage 内另建并绑定随机 mode `0700` quarantine。**根对象**在删除前
  先从当前 bound parent fd 以 `RENAME_EXCL` 移到 quarantine fd 下的随机名，再核对隔离后
  identity。根对象的隔离、身份校验和回滚与改动前相同。
- 根对象完成隔离和身份校验之后，子树不再逐个改名隔离。子项只通过已打开的目录 fd
  做 `fstatat(AT_SYMLINK_NOFOLLOW)` 和 `unlinkat`。子目录用 `O_DIRECTORY | O_NOFOLLOW`
  打开后递归，最后 `unlinkat(AT_REMOVEDIR)`。已经 unlink 的子项不会因为后续失败而恢复。
- 子项在这次 stat 和 unlink 之间身份发生变化时，停止删除并回滚根对象，不 unlink
  替换上来的对象。根对象的 quarantine 交换检测保持不变。
- root/final symlink 在 guard 和 executor 均被拒绝。child symlink 按 symlink entry 本身
  unlink，永远不跟随其目标；目录遍历也不跟随 symlink。

## 4. Trash、回滚与人工恢复

- trash 模式只把 `<canonical-parent>/<stage>/<final-component>` 传给 Foundation Trash，
  从不把原始选择路径直接传入。调用前后都验证 stage 的 parent-relative identity 与 fd
  identity；成功后只有 stage fd 下 final component 明确返回 `ENOENT` 才确认已移走。
  `ENOTDIR`、I/O 错误或“handler 成功但对象仍存在”都不能当作成功。
- 自动回滚使用 `RENAME_EXCL` 恢复到原 parent/final name，因此不会覆盖并发 replacement。
  恢复后必须重新验证 exact identity。
- 若排他恢复失败，executor 只在重新打开并验证 stage/quarantine 绑定、且每个保留 entry
  identity 精确匹配时发布 live `recoveryPath` / recovery bundle。无法验证时不会发布可能
  指向别的对象的路径。
- CLI 和 SwiftUI 展示 exact recovery path，并只提供 Finder reveal；产品不会自动移动、
  重命名、恢复或删除 recovery bundle。非空 recovery stage 不进入普通 cleanup。

## 5. 非文件路径执行面

### iOS 模拟器

- `IOSSimulatorsModule` 的设备与 runtime 是 command-backed 对象，不进入 `DeletionGuard`、
  `Deleter`、`SecureDeletionExecutor`、stage 或 quarantine，也不享有 device/inode/no-follow
  保证。
- 模块只接受严格解析且无重复的 UDID / runtime identifier。non-dry 删除前必须从
  authoritative `simctl list devices -j` / `simctl list runtimes -j` 状态确认 identifier
  存在；随后只把该 identifier 作为 `xcrun simctl delete` 或
  `xcrun simctl runtime delete` 的独立参数。
- 删除后必须再次读取并严格解析 authoritative `simctl` 状态。只有删除命令成功且对应
  identifier 已消失才报告为 verified；命令失败、前后状态无法解析、删除前不存在或删除后
  仍存在都 fail closed，且不归属 `actualFreed`。

### Docker 磁盘镜像

- `disk-image` 候选只在 dry-run 中生成 preview；non-dry 不调用文件删除、Docker 命令或
  `SecureDeletionExecutor`，而是返回“在 Docker Desktop 中处理”的结构化失败提示。
- Docker 的常规 cache、log 与 buildx 文件系统候选才进入第 1–4 节的
  `DeletionGuard → SecureDeletionExecutor` 链路。

## 6. Dry-run 与报告事实

- 对 filesystem-path 候选，dry-run 只执行模块候选策略、`DeletionGuard` 和适用的内容漂移
  检查，然后生成 preview。它对每个条目的 executor 调用数为零，也不会创建 stage、调用
  Trash、执行 unlink/rename，或为了清理候选而写入/清除缓存。
- 对模拟器命令对象，dry-run 只验证选择 payload 中严格的 UDID / runtime identifier 并生成
  preview，不调用删除命令；删除前后 authoritative state verification 是 non-dry 删除契约。
  Docker disk-image 的 dry-run 同样只生成 preview。
- `CleanupReport` 区分三类事实：preview/成功处理的 `expectedSize`、已验证永久删除的
  `actualFreed`、已验证移入废纸篓的 `trashedSize`。失败目标不进入 expected；trash 在用户
  清空废纸篓前不是已释放空间，history 也只累计 actual freed。

## 7. 威胁边界

DevClean 以当前用户权限运行，不获得额外 entitlement、root 权限或跨用户权限。随机 `0700`
filesystem-path stage/quarantine 隔离并不构成针对当前 same-UID 恶意进程的权限边界。

本设计保护的重点是陈旧扫描结果、普通同名替换竞态、预持有旧 target-directory fd 的并发
写入，以及可检测的 stage/identity/fingerprint 漂移。它不宣称能够击败完全控制当前账户、
能够调试/注入本进程，或能枚举随机私有目录并赢得最终 path-based Trash 或 POSIX 指令窗口
的恶意进程。检测到的漂移会 fail closed，但没有按 inode 条件执行的系统调用时，事后检测
不能被描述成对恶意 same-UID 交换的原子防护。

这些 filesystem-path 限定不应被解读为 `simctl` 命令对象的 inode 级保护；模拟器的可信事实
来自严格 identifier 与删除前后的 authoritative `simctl` 状态。

## 8. Core 删除原语核对

`rg -n "removeItem\\(|trashItem\\(" Sources/MacCleanerCore` 的预期结果只有：

- `SecureDeletionExecutor` 调用其注入的 `trashItem(stagedURL)`，生产默认实现再调用
  `FileManager.trashItem`。传入值是经过 stage 绑定检查的 staged path，不是原始路径。
- `AIAssessmentCache.removeAll` 删除 actor 自己配置和管理的 cache file；损坏恢复会删除同一
  cache path 派生的固定 `.corrupt` 文件，再移动损坏文件。它们属于缓存生命周期，不是用户
  选择的清理目标，也不经过清理模块的删除权限链路。

永久清理的预期原语只有 `POSIXSecureDeletionFileSystem.unlink` 内的 `unlinkat`；上层不直接
调用 `FileManager.removeItem`。若 grep 结果新增，必须逐项证明对象所有权与边界，或接入上述
guard/stage/executor 链路。

## 9. 测试安全

- 会执行真实 permanent/POSIX 删除的测试只能操作
  `FileManager.default.temporaryDirectory` / `NSTemporaryDirectory()` 下带 UUID 的精确 fixture。
- trash 契约测试必须注入 recording/fake handler；测试不得调用真实 Foundation Trash，
  不得在真实 `~/Library/Caches`、`~/.Trash`、`/Applications` 或 `/Library` 建立或清理对象。
- simctl 删除测试必须使用 scripted `MockShellExecutor`。测试 teardown 只能删除本测试创建的
  精确临时 fixture，不得使用真实 home 或宽泛路径。
