# Cleanup Report and Secure Deletion Implementation Plan

> **For Codex:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task.

**Goal:** 修正 dry-run、永久删除和废纸篓三种数值语义，并通过同父目录原子隔离消除“校验对象 A、实际删除对象 B”的路径替换窗口。

**Architecture:** CleanupReport 以 expectedSize、actualFreed、trashedSize 三个互不回填的事实量为核心。DeletionGuard 返回规范化父目录和最终组件；SecureDeletionExecutor 用 parent fd + fstatat + 随机 stage 目录 + renameat 将目标原子隔离，再复核身份。永久删除只操作隔离目录 fd，废纸篓只接收隔离路径；失败尝试原子回滚，回滚失败返回 recoveryPath。Deleter 与 AppUninstallerService 共用该执行器。

**Tech Stack:** Swift 5.9、Foundation、Darwin POSIX、Swift Testing、现有 CLI/SwiftUI。

**Dependency:** 普通模块可在共享遍历计划后执行；AppUninstallerService 的最终接入应在 2026-08-26-general-application-scanning.md Task 4 之后。

**Safety boundary:** 所有删除测试只使用 FileManager.default.temporaryDirectory 下由测试创建的精确目录。实现期间不得对真实 home、/Applications 或 /Library 执行非 dry-run 清理。

**Out of Scope:** 不修改 API Key 的 UserDefaults 存储，不接入 Keychain；不修改模块失败展示语义；不扩大现有删除允许根。

---

## Task 1: 固定清理报告的三种数值语义

**Files:**
- Modify: Sources/MacCleanerCore/Models/CleanupReport.swift
- Modify: Sources/MacCleanerCore/Services/Deleter.swift
- Modify: Sources/MacCleanerCore/Modules/DockerModule.swift
- Modify: Sources/MacCleanerCore/Modules/IOSSimulatorsModule.swift
- Modify: Tests/MacCleanerTests/Services/DeleterTests.swift
- Modify: Tests/MacCleanerTests/Services/CleanupHistoryTests.swift
- Modify: Tests/MacCleanerTests/Modules/IOSSimulatorsModuleTests.swift
- Modify: Tests/MacCleanerTests/Modules/ModuleSemanticTests.swift

**Step 1: 写失败测试**

~~~swift
@Test func explicitZeroActualFreedIsPreserved() {
    let report = CleanupReport(
        module: .applicationCaches,
        deletedItems: [.movedToTrash(path: "/a", expectedSize: 100, verified: true)],
        expectedSize: 100,
        actualFreed: 0
    )
    #expect(report.expectedSize == 100)
    #expect(report.actualFreed == 0)
    #expect(report.trashedSize == 100)
    #expect(report.totalFreed == 0)
}

@Test func previewDoesNotPretendBytesWereFreed() {
    let item = CleanedItem.previewed(path: "/a", expectedSize: 100)
    #expect(item.actualFreed == 0)
    #expect(item.movedToTrash == false)
    #expect(item.verified == false)
}
~~~

另测：

- permanentlyRemoved verified true 才计 actualFreed。
- movedToTrash 永远 actualFreed 0。
- init 未传 override 时从成功条目求和；显式传 0 不被覆盖。
- failed item 大小不进入 expectedSize。
- CleanupHistoryStore 只累计 actualFreed，dry-run 和 trash 为 0。

**Step 2: 运行测试确认失败**

Run: swift test --filter DeleterTests && swift test --filter CleanupHistoryTests

Expected: 当前 totalFreed 和 init 的 > 0 fallback 使测试失败。

**Step 3: 实现工厂与可选 override**

~~~swift
public struct CleanedItem: Sendable {
    public let path: String
    public let expectedSize: Int64
    public let actualFreed: Int64
    public let verified: Bool
    public let movedToTrash: Bool

    public static func previewed(path: String, expectedSize: Int64) -> Self {
        .init(path: path, expectedSize: expectedSize, actualFreed: 0,
              verified: false, movedToTrash: false)
    }

    public static func permanentlyRemoved(
        path: String, expectedSize: Int64, verified: Bool
    ) -> Self {
        .init(path: path, expectedSize: expectedSize,
              actualFreed: verified ? expectedSize : 0,
              verified: verified, movedToTrash: false)
    }

    public static func movedToTrash(
        path: String, expectedSize: Int64, verified: Bool
    ) -> Self {
        .init(path: path, expectedSize: expectedSize, actualFreed: 0,
              verified: verified, movedToTrash: true)
    }
}
~~~

CleanupReport initializer 改为 expectedSize: Int64? = nil、actualFreed: Int64? = nil，并使用 nil coalescing 而不是 > 0。totalFreed 只返回 actualFreed，并加 deprecated message 指向 actualFreed。

expectedSize 定义为“通过执行前验证、已预览或成功处理的条目预计大小”，不含失败项；trashedSize 从 movedToTrash success 求和；discrepancy = expectedSize - actualFreed - trashedSize。

**Step 4: 迁移生产与测试构造点**

运行：

Run: rg -n "CleanedItem\\(path:.*size:" Sources Tests

将 dry-run 改为 previewed，废纸篓改为 movedToTrash，永久删除改为 permanentlyRemoved。Docker/iOS Simulator 的外部命令只有在退出码成功且验证成立时才能使用 permanentlyRemoved。

**Step 5: 运行测试**

Run: swift test --filter DeleterTests && swift test --filter CleanupHistoryTests && swift test --filter IOSSimulatorsModuleTests && swift test --filter ModuleSemanticTests

Expected: PASS。

**Step 6: Commit**

Run: git add Sources/MacCleanerCore/Models/CleanupReport.swift Sources/MacCleanerCore/Services/Deleter.swift Sources/MacCleanerCore/Modules/DockerModule.swift Sources/MacCleanerCore/Modules/IOSSimulatorsModule.swift Tests/MacCleanerTests/Services/DeleterTests.swift Tests/MacCleanerTests/Services/CleanupHistoryTests.swift Tests/MacCleanerTests/Modules/IOSSimulatorsModuleTests.swift Tests/MacCleanerTests/Modules/ModuleSemanticTests.swift && git commit -m "Core: make cleanup byte semantics explicit"

## Task 2: 扩展 DeletionGuard 的 descriptor-ready 输出

**Files:**
- Modify: Sources/MacCleanerCore/Services/DeletionGuard.swift
- Modify: Tests/MacCleanerTests/Services/DeletionGuardTests.swift
- Create: Sources/MacCleanerCore/Models/DeletionContentFingerprint.swift

**Step 1: 写失败测试**

断言 ValidatedTarget 返回 canonicalParentPath 和 finalComponent；finalComponent 为空、为 . 或 .. 时拒绝。父目录经过 symlink 时 canonicalParentPath 是 realpath，但 final component 不跟随。

~~~swift
let target = try guardrail.validatedTarget(
    path: child,
    expectedIdentity: expected
)
#expect(target.canonicalParentPath == canonicalParent)
#expect(target.finalComponent == "child")
#expect(target.canonicalPath == canonicalParent + "/child")
~~~

**Step 2: 运行测试确认失败**

Run: swift test --filter DeletionGuardTests

Expected: 新字段不存在。

**Step 3: 实现输出和内容指纹**

~~~swift
public struct DeletionContentFingerprint: Sendable, Equatable {
    public let modificationNanoseconds: Int64
    public let logicalSize: Int64
}

public struct ValidatedTarget: Equatable, Sendable {
    public let identity: FileIdentity
    public let canonicalParentPath: String
    public let finalComponent: String
    public let canonicalPath: String
}
~~~

validatedTarget 保持现有允许根、保护路径、symlink、identity 检查；新增 final component 校验。canonicalPath 必须由 canonicalParentPath + finalComponent 唯一构造，后续不得重新解析用户原始 path。

**Step 4: 运行测试**

Run: swift test --filter DeletionGuardTests

Expected: PASS。

**Step 5: Commit**

Run: git add Sources/MacCleanerCore/Services/DeletionGuard.swift Sources/MacCleanerCore/Models/DeletionContentFingerprint.swift Tests/MacCleanerTests/Services/DeletionGuardTests.swift && git commit -m "Core: return descriptor-ready deletion targets"

## Task 3: 实现可测试的 POSIX 原子隔离层

**Files:**
- Create: Sources/MacCleanerCore/Services/SecureDeletionFileSystem.swift
- Create: Sources/MacCleanerCore/Services/POSIXSecureDeletionFileSystem.swift
- Create: Sources/MacCleanerCore/Services/SecureDeletionExecutor.swift
- Create: Tests/MacCleanerTests/Services/POSIXSecureDeletionFileSystemTests.swift
- Create: Tests/MacCleanerTests/Services/SecureDeletionExecutorTests.swift

**Step 1: 写失败测试**

只在临时目录覆盖：

- 普通文件和非空目录能 stage 后永久删除。
- root 目标是 symlink 时拒绝；目录内部 symlink 只删除链接对象，不跟随。
- stage 名不可预测且使用 0700。
- initial fstatat 前身份变化拒绝，原路径对象保留。
- initial fstatat 后、renameat 前替换：stage 后复核失败并回滚，不删除替换对象。
- renameat 后原路径创建新对象：只删除 staged 原对象，新对象保留。
- trash 失败自动回滚。
- 回滚时原名被占用：返回 recoveryRequired，recoveryPath 指向仍存在的 staged 对象。
- 成功、失败都关闭 fd；空 stage 目录被清理。

**Step 2: 运行测试确认失败**

Run: swift test --filter SecureDeletionExecutorTests

Expected: 新类型不存在。

**Step 3: 实现 POSIX adapter**

接口固定覆盖以下能力：

~~~swift
protocol SecureDeletionFileSystem: Sendable {
    func openDirectory(path: String) throws -> Int32
    func close(_ fd: Int32)
    func identity(parentFD: Int32, name: String) throws -> FileIdentity
    func fingerprint(parentFD: Int32, name: String) throws -> DeletionContentFingerprint
    func createDirectory(parentFD: Int32, name: String, mode: mode_t) throws
    func openDirectory(parentFD: Int32, name: String) throws -> Int32
    func rename(fromParentFD: Int32, fromName: String,
                toParentFD: Int32, toName: String) throws
    func unlink(parentFD: Int32, name: String, removeDirectory: Bool) throws
    func childNames(directoryFD: Int32) throws -> [String]
}
~~~

POSIX 实现要求：

- open/openat 都用 O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW。
- identity/fingerprint 使用 fstatat(parentFD, name, &status, AT_SYMLINK_NOFOLLOW)。
- create stage 使用 mkdirat mode 0700，UUID 名冲突最多重试 8 次。
- rename 使用 renameat，同一 parent 下 stage，不能跨卷。
- childNames 用 dup + fdopendir/readdir，过滤 . 和 ..；closedir 只关闭 dup，不关闭原 fd。
- errno 映射为带 operation/path/errno 的 SecureDeletionFileSystemError。
- 所有 fd 用 withExtendedLifetime/defer 成对关闭。

**Step 4: 实现 executor 状态机**

~~~swift
public enum SecureDeletionMode: Sendable {
    case permanent
    case trash
}

public enum SecureDeletionResult: Sendable {
    case cleaned(CleanedItem)
    case failed(FailedItem)
}

public struct SecureDeletionExecutor: Sendable {
    public func execute(
        target: DeletionGuard.ValidatedTarget,
        expectedSize: Int64,
        expectedFingerprint: DeletionContentFingerprint?,
        mode: SecureDeletionMode
    ) -> SecureDeletionResult
}
~~~

顺序不得调整：

1. open canonicalParentPath。
2. fstatat finalComponent，复核 identity；存在 fingerprint 时复核 mtime/size。
3. 在同父目录创建 .mac-cleaner-stage-UUID，打开 stage fd。
4. renameat parent/name -> stage/name。
5. fstatat stage/name，再次复核扫描 identity；不一致立即尝试 renameat 回滚。
6. permanent：若目录，用 openat + childNames + fstatat + unlinkat 自底向上；所有中间目录 O_NOFOLLOW。若文件/链接子项，用 unlinkat flags 0。最后移除 staged 根。
7. trash：只对 canonicalParent/.stage/name 调 FileManager.trashItem；成功必须确认 staged name 不存在。
8. 失败先回滚；原名存在或其他原因导致回滚失败时保留 stage，返回 recoveryRequired + recoveryPath。
9. stage 为空时 unlinkat AT_REMOVEDIR；清理失败只追加诊断，不扩大删除。
10. 后续步骤永远不再访问原始 user path；rename 后原名的新对象永远不能成为删除目标。

新增 internal SecureDeletionHooks，默认全空，仅 @testable initializer 可注入：

~~~swift
struct SecureDeletionHooks: Sendable {
    var afterInitialIdentityCheck: (@Sendable () -> Void)?
    var afterStagingBeforeIdentityCheck: (@Sendable () -> Void)?
}
~~~

它只用于确定性构造竞态，不进入 public API。

**Step 5: 扩展错误模型**

FailureReason 增加 stagingFailed、recoveryRequired。FailedItem 增加 recoveryPath: String?；localizedDescription 明确说明：

- stagingFailed：“无法安全隔离目标，原文件未删除”。
- recoveryRequired：“自动回滚失败，请从隔离路径恢复”。

权限、notFound、identityChanged、contentModified、diskFull 继续按 errno/现有 Cocoa error 精确映射。

**Step 6: 运行测试**

Run: swift test --filter POSIXSecureDeletionFileSystemTests && swift test --filter SecureDeletionExecutorTests

Expected: PASS；所有测试只接触临时目录。

**Step 7: Commit**

Run: git add Sources/MacCleanerCore/Services/SecureDeletionFileSystem.swift Sources/MacCleanerCore/Services/POSIXSecureDeletionFileSystem.swift Sources/MacCleanerCore/Services/SecureDeletionExecutor.swift Sources/MacCleanerCore/Models/CleanupReport.swift Tests/MacCleanerTests/Services/POSIXSecureDeletionFileSystemTests.swift Tests/MacCleanerTests/Services/SecureDeletionExecutorTests.swift && git commit -m "Core: atomically stage targets before deletion"

## Task 4: 让 Deleter 和应用卸载共用 SecureDeletionExecutor

**Files:**
- Modify: Sources/MacCleanerCore/Services/Deleter.swift
- Modify: Sources/MacCleanerCore/Services/AppUninstallerService.swift
- Modify: Sources/MacCleanerCore/Models/AppResidualFiles.swift
- Modify: Tests/MacCleanerTests/Services/DeleterTests.swift
- Modify: Tests/MacCleanerTests/Services/AppUninstallerServiceTests.swift
- Create: Tests/MacCleanerTests/Services/DeletionRaceIntegrationTests.swift

**Step 1: 写失败测试**

Deleter：

- dry-run 只运行 guard/content validation，不创建 stage。
- trash 成功 report: expected > 0、trashedSize > 0、actualFreed == 0。
- permanent 只有 staged target 验证删除后才 actualFreed > 0。
- validation failure 不进入 expectedSize。
- race hook 产生 recoveryPath 时报告保留。

AppUninstaller：

- app bundle 与 residual 都通过同一个 fake SecureDeletionExecuting 记录调用。
- app 身份变化和 residual 身份变化均拒绝。
- shared/heuristic 条目只有用户明确传入才执行，但执行层仍做相同 guard。
- bytesMovedToTrash 只累加 cleaned movedToTrash 条目。
- structured failures 保留 reason/recoveryPath。

**Step 2: 运行测试确认失败**

Run: swift test --filter DeleterTests && swift test --filter AppUninstallerServiceTests

Expected: 当前仍直接 FileManager.removeItem/trashItem。

**Step 3: 注入执行器协议并重构 Deleter**

~~~swift
public protocol SecureDeletionExecuting: Sendable {
    func execute(
        target: DeletionGuard.ValidatedTarget,
        expectedSize: Int64,
        expectedFingerprint: DeletionContentFingerprint?,
        mode: SecureDeletionMode
    ) -> SecureDeletionResult
}
~~~

Deleter：

- 构造时注入 executor。
- 每项只调用 DeletionGuard 一次；实际身份复核由 executor 的 fstatat 完成，不再使用第二次路径型 validate。
- enforceContentDrift 时传入 recorded mtime/size fingerprint。
- dry-run 成功追加 previewed；失败追加 FailedItem。
- 非 dry-run 根据 SecureDeletionResult 分类。
- expectedSize 由成功 preview/cleaned 项求和，actualFreed/trashedSize 由工厂事实求和。
- 删除旧 FileManager 直接 remove/trash 和路径型删除后验证。

**Step 4: 重构 AppUninstallerService**

UninstallReport 增加：

~~~swift
public let appFailure: FailedItem?
public let residualFailures: [FailedItem]
public var failures: Int {
    (appFailure == nil ? 0 : 1) + residualFailures.count
}
~~~

保留旧 failures 只读兼容。

- appBundlePolicy/residualPolicy 继续产生独立 DeletionGuard。
- app bundle 的结构检查允许 Applications 根的直接 .app 或一层分类目录下的 .app；更深层路径、非 .app 和系统目录继续拒绝。
- app 和每个 residual 均 validatedTarget 后交 executor mode trash。
- 不自行调用 FileManager.trashItem。
- 卸载成功使 ApplicationScanSnapshot 失效。
- recoveryRequired 在 UI 报告中显示 recoveryPath，不能只显示计数。

**Step 5: 运行竞态与服务测试**

Run: swift test --filter DeletionRaceIntegrationTests && swift test --filter DeleterTests && swift test --filter AppUninstallerServiceTests

Expected: PASS；替换对象没有被删除。

**Step 6: Commit**

Run: git add Sources/MacCleanerCore/Services/Deleter.swift Sources/MacCleanerCore/Services/AppUninstallerService.swift Sources/MacCleanerCore/Models/AppResidualFiles.swift Tests/MacCleanerTests/Services/DeleterTests.swift Tests/MacCleanerTests/Services/AppUninstallerServiceTests.swift Tests/MacCleanerTests/Services/DeletionRaceIntegrationTests.swift && git commit -m "Core: use secure staging for cleanup and uninstall"

## Task 5: 修正 CLI、历史和 SwiftUI 汇总文案

**Files:**
- Modify: Sources/MacCleanerCLI/Commands/CleanCommand.swift
- Modify: Sources/MacCleanerCLI/Commands/InteractiveCommand.swift
- Modify: Sources/MacCleanerCore/Services/CleanupHistoryStore.swift
- Modify: Sources/MacCleanerApp/Features/Cleanup/CleanupViewModel.swift
- Modify: Sources/MacCleanerApp/Features/Cleanup/CleanupView.swift
- Modify: Sources/MacCleanerApp/Features/AppUninstaller/AppUninstallerView.swift
- Modify: Tests/MacCleanerTests/Services/CLICleanBehaviorTests.swift
- Modify: Tests/MacCleanerTests/Services/CLICleanCommandTests.swift
- Modify: Tests/MacCleanerTests/Services/CleanupHistoryTests.swift

**Step 1: 写失败测试**

精确断言三种 CLI 输出：

- dry-run：“预计可处理 100 B”，不得出现“已回收 100 B”。
- permanent：“实际释放 100 B”。
- trash：“已移入废纸篓 100 B，清空废纸篓后才释放”，实际释放为 0。
- 混合结果分别打印 actual、trash、failure count。
- CleanupHistoryStore 不累计 dry-run 或 trash。

**Step 2: 运行测试确认失败**

Run: swift test --filter CLIClean

Expected: CleanCommand/InteractiveCommand 仍汇总 report.totalFreed。

**Step 3: 实现独立汇总**

两个 CLI 分别累加 totalExpected、totalActualFreed、totalTrashed。分支规则：

~~~swift
if dryRun {
    print("预计可处理: \(ANSIStyle.coloredSize(totalExpected))")
} else {
    if totalActualFreed > 0 {
        print("实际释放: \(ANSIStyle.coloredSize(totalActualFreed))")
    }
    if totalTrashed > 0 {
        print("已移入废纸篓: \(ANSIStyle.coloredSize(totalTrashed))，清空后才释放")
    }
}
~~~

InteractiveCommand 同样不得使用 totalFreed 兼容属性。

SwiftUI Cleanup 已经分列 actual/trashed，补 dry-run wording 和 recoveryRequired 明细。AppUninstaller report 若有 recoveryPath，展示“需要恢复”路径及“在 Finder 中显示”动作；不自动移动或删除该路径。

CleanupHistoryStore 继续只写 report.actualFreed；添加显式测试防止未来回归。

**Step 4: 运行测试**

Run: swift test --filter CLIClean && swift test --filter CleanupHistoryTests

Expected: PASS。

**Step 5: Commit**

Run: git add Sources/MacCleanerCLI/Commands/CleanCommand.swift Sources/MacCleanerCLI/Commands/InteractiveCommand.swift Sources/MacCleanerCore/Services/CleanupHistoryStore.swift Sources/MacCleanerApp/Features/Cleanup/CleanupViewModel.swift Sources/MacCleanerApp/Features/Cleanup/CleanupView.swift Sources/MacCleanerApp/Features/AppUninstaller/AppUninstallerView.swift Tests/MacCleanerTests/Services/CLICleanBehaviorTests.swift Tests/MacCleanerTests/Services/CLICleanCommandTests.swift Tests/MacCleanerTests/Services/CleanupHistoryTests.swift && git commit -m "CLI: report preview trash and freed bytes honestly"

## Task 6: 全量安全验证

**Files:**
- Modify: README.md
- Create: docs/security/secure-deletion-invariants.md

**Step 1: 写安全不变量文档**

记录：

- 删除对象必须是 staged 后再次验证的 identity。
- 原路径在 rename 后不再被访问。
- symlink root 永远拒绝，子 symlink 永远不跟随。
- rollback 失败必须保留 recoveryPath。
- dry-run 零写入。
- AI/规则/ownership 无权绕过 DeletionGuard。
- 不对抗完全控制当前账户并调试本进程的攻击者。

**Step 2: 运行定向安全测试 10 次**

Run: for i in {1..10}; do swift test --filter SecureDeletionExecutorTests || exit 1; done

Expected: 10 次全部 PASS，无竞态 flaky。

**Step 3: 新鲜全量验证**

Run: swift build

Run: swift test

Run: xcodegen generate && xcodebuild test -project MacCleaner.xcodeproj -scheme MacCleanerApp -destination 'platform=macOS'

Run: swift run mac-cleaner clean --dry-run --dev-caches --yes

Expected: 全部 exit 0；最后一条仅预览。严禁去掉 --dry-run。

**Step 4: 检查无旧路径删除**

Run: rg -n "removeItem\\(|trashItem\\(" Sources/MacCleanerCore

Expected: 只存在 SecureDeletionExecutor 对 staged path 的 trashItem；永久删除只在 POSIX adapter 使用 unlinkat。任何例外必须在安全文档列明并有独立护栏测试。

**Step 5: Commit**

Run: git add README.md docs/security/secure-deletion-invariants.md && git commit -m "Docs: record secure deletion invariants"
