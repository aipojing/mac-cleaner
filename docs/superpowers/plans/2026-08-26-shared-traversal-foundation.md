# Shared Traversal Foundation Implementation Plan

> **For Codex:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task.

**Goal:** 把所有阻塞式 FTS 遍历移出 Swift cooperative thread pool，并让同一次扫描中的模块共享一份按根目录构建的内存快照，减少重复磁盘遍历且保持可取消。

**Architecture:** 新增进程级、固定宽度 2 的专用文件遍历执行器；异步调用只挂起等待，真正的 fts_open/fts_read 全部在 utility GCD worker 上运行。ScanCoordinator 汇总 CleanerModule.directorySizeRoots，由 TraversalSnapshotStore 按最小覆盖根惰性构建一次快照；模块通过 ScanContext.directoryMeasurement(at:) 读快照，未覆盖路径才走同一执行器的回退。快照仅存在于本次扫描，不建立 SQLite/FSEvents 常驻索引。

**Tech Stack:** Swift 5.9、Swift Concurrency、Foundation、Darwin FTS、Swift Testing、MacCleanerBenchmarks。

**Dependency:** 本计划必须先于 2026-08-26-general-application-scanning.md 执行。

**Out of Scope:** 不修改 API Key 的 UserDefaults 存储，不接入 Keychain；不修改“模块失败仍被整体界面视为完成”的现有行为；不建立跨启动持久化目录索引。

---

## Task 1: 建立专用阻塞遍历执行器

**Files:**
- Create: Sources/MacCleanerCore/Services/FileTraversalExecutor.swift
- Modify: Sources/MacCleanerCore/Services/FTSTraversalGate.swift
- Modify: Tests/MacCleanerTests/Services/FTSTraversalGateTests.swift
- Create: Tests/MacCleanerTests/Services/FileTraversalExecutorTests.swift

**Step 1: 先写失败测试**

覆盖以下契约：

~~~swift
@Suite(.serialized)
struct FileTraversalExecutorTests {
    @Test func limitsRunningJobsToTwo() async throws {
        let executor = FileTraversalExecutor(maxConcurrentJobs: 2)
        let probe = TraversalThreadProbe()

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    _ = try? await executor.run { token in
                        probe.enter()
                        defer { probe.exit() }
                        while !token.isCancelled && !probe.mayFinish {
                            usleep(1_000)
                        }
                        return 0
                    }
                }
            }
            await probe.waitUntilPeakIsTwo()
            probe.allowFinish()
        }

        #expect(probe.peak == 2)
    }

    @Test func cancellingQueuedJobNeverStartsOperation() async {
        // 两个 running job 占满 worker；第三个排队后取消。
        // 断言第三个抛 CancellationError 且 operationStarted == false。
    }

    @Test func cancellingRunningJobSetsToken() async {
        // operation 循环观察 token.isCancelled，取消 Task 后应及时退出。
    }
}
~~~

测试同时记录 operation 与调用方的线程标识，断言 operation 在专用 worker 上；不依赖固定线程号。

**Step 2: 运行测试确认失败**

Run: swift test --filter FileTraversalExecutorTests

Expected: 编译失败，FileTraversalExecutor 与 TraversalCancellationToken 不存在。

**Step 3: 实现执行器**

生产接口固定为：

~~~swift
public final class TraversalCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    public var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    fileprivate func cancel() {
        lock.withLock { cancelled = true }
    }

    public func checkCancellation() throws {
        if isCancelled { throw CancellationError() }
    }
}

public final class FileTraversalExecutor: @unchecked Sendable {
    public static let shared = FileTraversalExecutor(maxConcurrentJobs: 2)
    public let maxConcurrentJobs: Int

    public init(maxConcurrentJobs: Int)

    public func run<T: Sendable>(
        _ operation: @escaping @Sendable (TraversalCancellationToken) throws -> T
    ) async throws -> T
}
~~~

实现约束：

- 内部 concurrent DispatchQueue 使用 label MacCleaner.BlockingFileTraversal、QoS utility。
- NSLock 保护 activeJobs、FIFO pendingJobs 和 job 状态；队列元素以 start/cancelQueued/cancelRunning 三个 Sendable 闭包类型擦除。
- run 使用 withTaskCancellationHandler + withCheckedThrowingContinuation。排队取消时移出 FIFO 并只 resume 一次；运行取消只设置 token，由 FTS 循环退出。
- job 完成后锁内递减 active、取出下一项，所有 continuation resume 和 queue.async 都在锁外。
- pendingJobCount、activeJobCount 与 tracker 保持 internal，仅供测试。
- 同步兼容入口也提交给 shared executor 后用 semaphore 等结果，不能另建一套宽度为 2 的 gate。

FTSTraversalGate.withPermit 改为包装器：

~~~swift
static func withPermit<T: Sendable>(
    _ operation: @escaping @Sendable (TraversalCancellationToken) throws -> T
) async throws -> T {
    try await FileTraversalExecutor.shared.run(operation)
}
~~~

**Step 4: 运行定向测试**

Run: swift test --filter FileTraversalExecutorTests && swift test --filter FTSTraversalGateAsyncTests

Expected: PASS；排队取消、运行取消、峰值 2 均通过。

**Step 5: Commit**

Run: git add Sources/MacCleanerCore/Services/FileTraversalExecutor.swift Sources/MacCleanerCore/Services/FTSTraversalGate.swift Tests/MacCleanerTests/Services/FileTraversalExecutorTests.swift Tests/MacCleanerTests/Services/FTSTraversalGateTests.swift && git commit -m "Core: run file traversals on dedicated workers"

## Task 2: 迁移全部直接 FTS 调用

**Files:**
- Modify: Sources/MacCleanerCore/Services/DiskScanner.swift
- Modify: Sources/MacCleanerCore/Services/DiskTreeBuilder.swift
- Modify: Sources/MacCleanerCore/Modules/LargeFileScannerModule.swift
- Modify: Sources/MacCleanerCore/Modules/DuplicateFilesModule.swift
- Modify: Tests/MacCleanerTests/Services/FileMetadataIndexTests.swift
- Modify: Tests/MacCleanerTests/Services/DiskTreeBuilderTests.swift
- Modify: Tests/MacCleanerTests/Modules/LargeFileScannerStreamingTests.swift

**Step 1: 写失败测试**

在现有全局 FTS 测试中同时启动 directorySizes、DiskTreeBuilder、LargeFileScannerModule、DuplicateFilesModule，断言：

~~~swift
let snapshot = FTSTraversalGate.tracker.snapshot()
#expect(snapshot.totalEntries >= 4)
#expect(snapshot.peak <= FileTraversalExecutor.shared.maxConcurrentJobs)
#expect(snapshot.current == 0)
~~~

再用 20,000 个临时小文件覆盖每种扫描的运行中取消，等待后 executor 必须 active == 0 且 pending == 0。

**Step 2: 运行测试确认失败**

Run: swift test --filter FileMetadataIndexTests

Expected: 新 withPermit 签名使旧调用点编译失败，或取消断言失败。

**Step 3: 迁移 FTS 循环**

所有 async FTS 使用：

~~~swift
try await FTSTraversalGate.withPermit { cancellation in
    while let entry = fts_read(fts) {
        try cancellation.checkCancellation()
        // 保留现有处理逻辑。
    }
}
~~~

具体要求：

- DiskScanner.ftsDirectorySize 接收 TraversalCancellationToken；async 与 sync 都在 shared worker 执行。
- directorySizesBatch 不再按 paths.count 使用 concurrentPerform；提交一个 batch job 并在 job 内顺序处理路径。
- DiskTreeBuilder、大文件、重复文件每次 fts_read 都检查 token。
- 删除这些 worker 循环内的 Task.isCancelled；它不能代表父 async task 的取消。
- 保留 FTS_PHYSICAL、FTS_NOCHDIR、现有 FTS_XDEV 和硬链接去重语义。

**Step 4: 运行定向测试**

Run: swift test --filter FileMetadataIndexTests && swift test --filter DiskTreeBuilderTests && swift test --filter LargeFileScannerStreamingTests

Expected: PASS；无 executor 泄漏，峰值不超过 2。

**Step 5: Commit**

Run: git add Sources/MacCleanerCore/Services/DiskScanner.swift Sources/MacCleanerCore/Services/DiskTreeBuilder.swift Sources/MacCleanerCore/Modules/LargeFileScannerModule.swift Sources/MacCleanerCore/Modules/DuplicateFilesModule.swift Tests/MacCleanerTests/Services/FileMetadataIndexTests.swift Tests/MacCleanerTests/Services/DiskTreeBuilderTests.swift Tests/MacCleanerTests/Modules/LargeFileScannerStreamingTests.swift && git commit -m "Core: migrate FTS scans to dedicated traversal workers"

## Task 3: 建立单次扫描共享快照

**Files:**
- Create: Sources/MacCleanerCore/Models/TraversalSnapshot.swift
- Create: Sources/MacCleanerCore/Services/TraversalRootPlanner.swift
- Create: Sources/MacCleanerCore/Services/TraversalSnapshotBuilder.swift
- Create: Sources/MacCleanerCore/Services/TraversalSnapshotStore.swift
- Create: Tests/MacCleanerTests/Services/TraversalSnapshotStoreTests.swift

**Step 1: 写失败测试**

~~~swift
@Test func nestedRootsCollapseToSmallestCoveringSet() {
    let roots = TraversalRootPlanner.minimalRoots([
        "/tmp/home/Library/Caches",
        "/tmp/home/Library/Caches/com.example.app",
        "/tmp/home/Library/Logs",
    ])
    #expect(roots == ["/tmp/home/Library/Caches", "/tmp/home/Library/Logs"])
}

@Test func concurrentRequestsBuildOneSnapshot() async throws {
    let builder = CountingTraversalSnapshotBuilder()
    let store = TraversalSnapshotStore(roots: [root], builder: builder)
    async let first = store.measurement(at: childA)
    async let second = store.measurement(at: childB)
    _ = try await (first, second)
    #expect(await builder.buildCount(for: root) == 1)
}
~~~

另测：父目录 measurement 等于后代 allocated bytes 总和；同 dev/inode 硬链接只计一次；取消不发布半成品。

**Step 2: 运行测试确认失败**

Run: swift test --filter TraversalSnapshotStoreTests

Expected: 编译失败，快照类型不存在。

**Step 3: 实现数据模型和 root planner**

~~~swift
public struct DirectorySizeMeasurement: Sendable, Equatable {
    public let allocatedBytes: Int64
    public let entryCount: Int
    public let completed: Bool
}

public struct TraversalSnapshot: Sendable {
    public let root: String
    public let directories: [String: DirectorySizeMeasurement]
    public let identities: [String: FileIdentity]
    public let visitedEntryCount: Int

    public func measurement(at path: String) -> DirectorySizeMeasurement?
}
~~~

TraversalRootPlanner 必须标准化、去重并按路径组件边界做包含判断；Caches2 不得被 Caches 覆盖。

**Step 4: 实现 builder 与 store**

- Builder 在 FileTraversalExecutor 上单次 fts_open 根目录。
- 使用 FTS_DP 自底向上累计 st_blocks * 512；同一 dev/inode 在 snapshot 内只计一次。
- 符号链接只记录身份，不跟随；不可访问条目使祖先 completed = false。
- token 取消抛 CancellationError，不缓存半成品。
- TraversalSnapshotStore 为 actor，root 对应 building(Task) 或 ready(snapshot)；并发相同 root 复用同一个 Task。
- measurement(at:) 选择最深覆盖 root；不在声明 roots 内的路径通过 DiskScanner.directorySizeAsync 回退，并按 path 合并并发请求。
- store 生命周期仅随 ScanContext，不落盘。

**Step 5: 运行测试**

Run: swift test --filter TraversalSnapshotStoreTests

Expected: PASS。

**Step 6: Commit**

Run: git add Sources/MacCleanerCore/Models/TraversalSnapshot.swift Sources/MacCleanerCore/Services/TraversalRootPlanner.swift Sources/MacCleanerCore/Services/TraversalSnapshotBuilder.swift Sources/MacCleanerCore/Services/TraversalSnapshotStore.swift Tests/MacCleanerTests/Services/TraversalSnapshotStoreTests.swift && git commit -m "Core: add per-scan traversal snapshots"

## Task 4: 让模块通过 ScanContext 共享快照

**Files:**
- Modify: Sources/MacCleanerCore/Protocols/CleanerModule.swift
- Modify: Sources/MacCleanerCore/Models/ScanContext.swift
- Modify: Sources/MacCleanerCore/Services/ScanCoordinator.swift
- Modify: Tests/MacCleanerTests/Services/ScanCoordinatorTests.swift
- Create: Tests/MacCleanerTests/Services/SharedTraversalIntegrationTests.swift

**Step 1: 写失败测试**

两个 fake module 分别声明父/子 root，并发请求同一目录大小；断言 builder 只遍历一次、两个结果一致、模块输出顺序不变。

**Step 2: 运行测试确认失败**

Run: swift test --filter SharedTraversalIntegrationTests

Expected: CleanerModule 尚无 directorySizeRoots。

**Step 3: 扩展协议和上下文**

~~~swift
public protocol CleanerModule: Sendable {
    var identifier: ModuleIdentifier { get }
    var displayName: String { get }
    var description: String { get }
    var directorySizeRoots: [String] { get }
    func scan(context: ScanContext) async throws -> ScanResult
    func clean(items: [CleanableItem], dryRun: Bool) async throws -> CleanupReport
    func isAvailable() -> Bool
}

public extension CleanerModule {
    var directorySizeRoots: [String] { [] }
}
~~~

ScanContext 新增：

~~~swift
public let traversalStore: TraversalSnapshotStore

public func directoryMeasurement(at path: String) async throws -> DirectorySizeMeasurement {
    try await traversalStore.measurement(at: path)
}
~~~

ScanCoordinator 创建 context 前使用：

~~~swift
let roots = TraversalRootPlanner.minimalRoots(modules.flatMap(\.directorySizeRoots))
let traversalStore = TraversalSnapshotStore(roots: roots)
~~~

将同一 store 注入全部模块；整体取消时取消 store 中 building tasks。

**Step 4: 运行测试**

Run: swift test --filter ScanCoordinatorTests && swift test --filter SharedTraversalIntegrationTests

Expected: PASS。

**Step 5: Commit**

Run: git add Sources/MacCleanerCore/Protocols/CleanerModule.swift Sources/MacCleanerCore/Models/ScanContext.swift Sources/MacCleanerCore/Services/ScanCoordinator.swift Tests/MacCleanerTests/Services/ScanCoordinatorTests.swift Tests/MacCleanerTests/Services/SharedTraversalIntegrationTests.swift && git commit -m "Core: share traversal snapshots across scan modules"

## Task 5: 迁移常规模块的目录大小读取

**Files:**
- Modify: Sources/MacCleanerCore/Modules/ApplicationCachesModule.swift
- Modify: Sources/MacCleanerCore/Modules/AIToolCachesModule.swift
- Modify: Sources/MacCleanerCore/Modules/AndroidSDKModule.swift
- Modify: Sources/MacCleanerCore/Modules/DeveloperCachesModule.swift
- Modify: Sources/MacCleanerCore/Modules/DockerModule.swift
- Modify: Sources/MacCleanerCore/Modules/IOSSimulatorsModule.swift
- Modify: Sources/MacCleanerCore/Modules/SystemLogsModule.swift
- Modify: Sources/MacCleanerCore/Modules/XcodeModule.swift
- Modify: Tests/MacCleanerTests/Modules/AndroidSDKModuleTests.swift
- Modify: Tests/MacCleanerTests/Modules/DeveloperCachesExtendedTests.swift
- Modify: Tests/MacCleanerTests/Modules/DockerModuleTests.swift
- Modify: Tests/MacCleanerTests/Modules/IOSSimulatorsModuleTests.swift
- Modify: Tests/MacCleanerTests/Modules/ModuleSemanticTests.swift
- Modify: Tests/MacCleanerTests/Modules/SystemLogsModuleTests.swift
- Modify: Tests/MacCleanerTests/Modules/XcodeModuleEnhancedTests.swift
- Modify: Tests/MacCleanerTests/Services/ApplicationCachesTrashTests.swift

**Step 1: 补失败测试**

至少覆盖 ApplicationCaches、SystemLogs、DeveloperCaches、Xcode、AndroidSDK：注入只允许测试 home 的 TraversalSnapshotStore，断言不访问真实 home，且尺寸来自 snapshot。

**Step 2: 运行模块测试确认失败**

Run: swift test --filter ModuleSemanticTests

Expected: 新测试发现模块仍同步调用 DiskScanner.directorySize。

**Step 3: 迁移模块实现**

- 每个模块声明精确 directorySizeRoots；不允许用整个 home 兜底。
- async scan 中的 directorySize/directorySizesBatch 替换为 try await context.directoryMeasurement(at:)。
- 同一路径多处使用只请求一次。
- 大文件、重复文件、磁盘树保持专用单遍算法，但仍走专用 executor。
- 不改变现有规则、风险、阈值和模块失败展示语义。

迁移后运行：

Run: rg -n "directorySize\\(|directorySizesBatch\\(" Sources/MacCleanerCore/Modules

Expected: 常规模块 scan(context:) 内为 0 处；任何保留同步入口都必须有明确兼容注释。

**Step 4: 运行全部模块测试**

Run: swift test --filter Module

Expected: PASS。

**Step 5: Commit**

Run: git add Sources/MacCleanerCore/Modules/ApplicationCachesModule.swift Sources/MacCleanerCore/Modules/AIToolCachesModule.swift Sources/MacCleanerCore/Modules/AndroidSDKModule.swift Sources/MacCleanerCore/Modules/DeveloperCachesModule.swift Sources/MacCleanerCore/Modules/DockerModule.swift Sources/MacCleanerCore/Modules/IOSSimulatorsModule.swift Sources/MacCleanerCore/Modules/SystemLogsModule.swift Sources/MacCleanerCore/Modules/XcodeModule.swift Tests/MacCleanerTests/Modules/AndroidSDKModuleTests.swift Tests/MacCleanerTests/Modules/DeveloperCachesExtendedTests.swift Tests/MacCleanerTests/Modules/DockerModuleTests.swift Tests/MacCleanerTests/Modules/IOSSimulatorsModuleTests.swift Tests/MacCleanerTests/Modules/ModuleSemanticTests.swift Tests/MacCleanerTests/Modules/SystemLogsModuleTests.swift Tests/MacCleanerTests/Modules/XcodeModuleEnhancedTests.swift Tests/MacCleanerTests/Services/ApplicationCachesTrashTests.swift && git commit -m "Core: reuse directory measurements across modules"

## Task 6: 增加性能基准与全量验证

**Files:**
- Modify: Benchmarks/MacCleanerBenchmarks/main.swift
- Create: Tests/MacCleanerTests/Services/TraversalPerformanceContractTests.swift
- Modify: README.md

**Step 1: 增加确定性 traversal suite**

为 benchmark 增加 --suite traversal：临时生成 8 个模块会重复命中的目录树，分别运行 legacy 单路径测量与共享 snapshot，输出：

~~~json
{"suite":"traversal","legacy_fts_entries":16,"shared_fts_entries":2,"entry_reduction":0.875,"peak_concurrency":2,"stable_sizes":true}
~~~

exit 0 条件：

- stable_sizes 为 true。
- peak_concurrency 不超过 2。
- shared_fts_entries 不超过 legacy 的一半。
- 取消后 executor active/pending 都为 0。

**Step 2: 运行基准**

Run: swift run -c release MacCleanerBenchmarks --suite traversal

Expected: exit 0，遍历入口至少减少 50%。

**Step 3: 新鲜全量验证**

Run: swift build

Run: swift test

Run: xcodegen generate && xcodebuild test -project MacCleaner.xcodeproj -scheme MacCleanerApp -destination 'platform=macOS'

Expected: 全部 exit 0。若 MacCleaner.xcodeproj 有用户未提交改动，停止并报告，不能覆盖。

**Step 4: Commit**

Run: git add Benchmarks/MacCleanerBenchmarks/main.swift Tests/MacCleanerTests/Services/TraversalPerformanceContractTests.swift README.md && git commit -m "Benchmarks: enforce shared traversal performance"
