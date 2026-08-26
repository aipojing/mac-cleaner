# General Application Scanning Implementation Plan

> **For Codex:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task.

**Goal:** 建立对标 CleanMyMac 的普通 Applications 扫描：一次扫描获得全部应用、应用本体大小、关联资源和总大小；扫描完成后切换任意应用不再访问文件系统。同时让应用缓存基于真实安装目录动态归属，未知缓存也完整展示。

**Architecture:** ApplicationCatalogStore 先快速枚举 /Applications 与 ~/Applications，解析 bundle 元数据并优先使用 Spotlight 物理大小；ResidualDiscoverySnapshot 对标准 Library 根各浅枚举一次、每个 launch plist 解析一次，再用所有 app 的反向索引一次性归属候选。命中路径经共享 TraversalSnapshotStore 批量测量。ApplicationAssociationRules.json 仅补充已验证的精确相对路径；ResidualOwnership 控制批量选择。所有索引仅存在于页面会话，不写入文件清单或残留目录数据库。

**Tech Stack:** Swift 5.9、Foundation/AppKit、NSMetadataItem、Swift Concurrency、SwiftUI Observation、Swift Testing。

**Dependencies:** 先完成 2026-08-26-shared-traversal-foundation.md；安全删除接入由 2026-08-26-cleanup-report-secure-deletion.md 完成。

**Out of Scope:** 不修改 API Key 的 UserDefaults 存储，不接入 Keychain；不修改模块失败展示语义；不把应用或残留文件清单写入跨启动持久化索引。

---

## Task 1: 建立应用目录与 Spotlight 大小快路径

**Files:**
- Create: Sources/MacCleanerCore/Models/InstalledApplicationCatalog.swift
- Create: Sources/MacCleanerCore/Services/ApplicationBundleSizeProvider.swift
- Create: Sources/MacCleanerCore/Services/ApplicationCatalogStore.swift
- Modify: Sources/MacCleanerCore/Models/InstalledApp.swift
- Create: Tests/MacCleanerTests/Services/ApplicationCatalogStoreTests.swift
- Create: Tests/MacCleanerTests/Services/ApplicationBundleSizeProviderTests.swift

**Step 1: 写失败测试**

覆盖：

- /Applications 直接 app 与一层分类目录中的 app。
- ~/Applications 直接 app。
- 不纳入 /System/Applications。
- 相同 canonical path 去重；重复 bundle ID 的不同路径不合并，各自保留稳定 catalog key。
- 损坏 Info.plist 跳过并记录诊断，不中断全量扫描。
- 本地化名称优先级保持现有 resolvedName 规则。
- Spotlight 返回正物理大小时，TraversalSnapshotBuilder build count 为 0。
- Spotlight 返回 nil 或 0 时，才调用共享遍历测量。
- 每发现一个 app 立即触发 discovered 回调。

核心测试：

~~~swift
@Test func spotlightHitDoesNotTraverseBundle() async throws {
    let sizes = StubApplicationBundleSizeProvider(values: [appPath: 42_000])
    let traversals = CountingTraversalSnapshotBuilder()
    let store = ApplicationCatalogStore(
        roots: [applications],
        sizeProvider: sizes,
        traversalBuilder: traversals
    )

    let catalog = try await store.catalog()
    #expect(catalog.applications.single?.bundleSize == 42_000)
    #expect(await traversals.totalBuildCount == 0)
}
~~~

**Step 2: 运行测试确认失败**

Run: swift test --filter ApplicationCatalogStoreTests

Expected: 新类型不存在。

**Step 3: 实现模型与 size provider**

~~~swift
public struct ApplicationCatalogKey: Hashable, Sendable, Codable {
    public let bundleIdentifier: String
    public let canonicalPath: String
}

public struct InstalledApp: Identifiable, Sendable, Hashable {
    public let id: UUID
    public let catalogKey: ApplicationCatalogKey
    public let name: String
    public let executableName: String?
    public let bundleID: String
    public let version: String
    public let path: String
    public let bundleSize: Int64
    public let iconPath: String?
    public let vendorToken: String?
    public let productToken: String?
    public let fileIdentity: FileIdentity?
}
~~~

保留旧 initializer 作为测试兼容层，由 bundleID + standardized path 自动构造 catalogKey。

~~~swift
public protocol ApplicationBundleSizeProviding: Sendable {
    func physicalSize(at appURL: URL) -> Int64?
}

public struct SpotlightApplicationBundleSizeProvider: ApplicationBundleSizeProviding {
    public func physicalSize(at appURL: URL) -> Int64? {
        guard let item = NSMetadataItem(url: appURL),
              let number = item.value(forAttribute: kMDItemPhysicalSize as String) as? NSNumber,
              number.int64Value > 0
        else { return nil }
        return number.int64Value
    }
}
~~~

只接受 kMDItemPhysicalSize 正值，不能回退逻辑大小。

**Step 4: 实现 catalog store**

~~~swift
public struct InstalledApplicationCatalog: Sendable {
    public let applications: [InstalledApp]
    public let byKey: [ApplicationCatalogKey: InstalledApp]
    public let byBundleIdentifier: [String: [ApplicationCatalogKey]]
    public let byNormalizedName: [String: [ApplicationCatalogKey]]
    public let byExecutableName: [String: [ApplicationCatalogKey]]
    public let byVendorProductToken: [String: [ApplicationCatalogKey]]
    public let diagnostics: [ApplicationCatalogDiagnostic]
}
~~~

实现要求：

- actor 枚举两个允许根及其直接子项；只有子项不是 app 时才向下枚举一层，绝不递归整个 Applications。
- 每个 bundle 的 Contents/Info.plist 只读一次。
- 先发布 Spotlight 命中的 app；缺失大小的 app path 一次性交给 TraversalRootPlanner/TraversalSnapshotStore 校准，再发布更新。
- catalog() 并发调用复用同一个 build Task；refresh() 取消旧 generation。
- app 根 mtime 改变或显式 refresh 才失效。
- 不写 UserDefaults、SQLite 或文件。

**Step 5: 运行测试**

Run: swift test --filter ApplicationCatalogStoreTests && swift test --filter ApplicationBundleSizeProviderTests

Expected: PASS。

**Step 6: Commit**

Run: git add Sources/MacCleanerCore/Models/InstalledApplicationCatalog.swift Sources/MacCleanerCore/Models/InstalledApp.swift Sources/MacCleanerCore/Services/ApplicationBundleSizeProvider.swift Sources/MacCleanerCore/Services/ApplicationCatalogStore.swift Tests/MacCleanerTests/Services/ApplicationCatalogStoreTests.swift Tests/MacCleanerTests/Services/ApplicationBundleSizeProviderTests.swift && git commit -m "Core: add fast installed application catalog"

## Task 2: 增加受约束的应用关联规则

**Files:**
- Modify: Package.swift
- Create: Sources/MacCleanerCore/Models/ApplicationAssociationRule.swift
- Create: Sources/MacCleanerCore/Services/ApplicationAssociationRuleStore.swift
- Create: Sources/MacCleanerCore/Resources/ApplicationAssociationRules.json
- Create: Tests/MacCleanerTests/Services/ApplicationAssociationRuleStoreTests.swift

**Step 1: 写失败测试**

合法规则展开为允许根下的精确路径；绝对路径、../ 越界、空模板、递归 glob、未知模板变量、未知 root/ownership/字段、冲突重复规则必须被拒绝并产生诊断。

固定 schema：

~~~json
{
  "version": 1,
  "applications": [
    {
      "bundleIdentifier": "com.google.Chrome",
      "aliases": ["Google Chrome", "Chrome"],
      "paths": [
        {
          "root": "applicationSupport",
          "template": "Google/Chrome",
          "ownership": "exclusive"
        }
      ]
    }
  ]
}
~~~

**Step 2: 运行测试确认失败**

Run: swift test --filter ApplicationAssociationRuleStoreTests

Expected: 类型和 Bundle.module 资源不存在。

**Step 3: 添加资源 target 与模型**

Package.swift 的 MacCleanerCore target 增加 resources: [.process("Resources")]。

~~~swift
public enum ApplicationAssociationRoot: String, Codable, Sendable {
    case applicationSupport, caches, logs, preferences, launchAgents
    case launchDaemons, savedApplicationState, containers
    case groupContainers, applicationScripts, httpStorages, webKit
    case userDiagnosticReports, systemDiagnosticReports
}

public struct ApplicationAssociationPathRule: Codable, Sendable {
    public let root: ApplicationAssociationRoot
    public let template: String
    public let ownership: ResidualOwnership
}
~~~

只支持精确相对模板及四个模板变量：${bundleID}、${appName}、${vendor}、${product}。展开后 standardized，并断言仍在 root 的路径组件边界内。

**Step 4: 填入第一批可验证规则**

只写已有 fixture 可验证的 Chrome、Firefox、Edge、VS Code、微信、飞书、钉钉、Slack、Zoom、Figma、Notion、Docker Desktop、1Password、Raycast。不确定规则不写，交给通用 matcher 的 heuristic/unknown。

**Step 5: 运行测试**

Run: swift test --filter ApplicationAssociationRuleStoreTests && swift build

Expected: PASS；SwiftPM 不再报告 Resources 未处理。

**Step 6: Commit**

Run: git add Package.swift Sources/MacCleanerCore/Models/ApplicationAssociationRule.swift Sources/MacCleanerCore/Services/ApplicationAssociationRuleStore.swift Sources/MacCleanerCore/Resources/ApplicationAssociationRules.json Tests/MacCleanerTests/Services/ApplicationAssociationRuleStoreTests.swift && git commit -m "Core: add bounded application association rules"

## Task 3: 构建全应用一次性的残留发现快照

**Files:**
- Modify: Sources/MacCleanerCore/Models/AppResidualFiles.swift
- Create: Sources/MacCleanerCore/Models/ResidualDiscoverySnapshot.swift
- Create: Sources/MacCleanerCore/Services/ResidualDiscoverySnapshotBuilder.swift
- Modify: Sources/MacCleanerCore/Services/AppResidualMatcher.swift
- Create: Tests/MacCleanerTests/Services/ResidualDiscoverySnapshotBuilderTests.swift
- Modify: Tests/MacCleanerTests/Services/AppUninstallerResidualMatcherTests.swift

**Step 1: 写失败测试**

用 200 个 synthetic apps、5,000 个标准根条目验证：

- 每个根 contentsOfDirectory 只调用一次，与 app 数无关。
- 每个 LaunchAgent/Daemon plist 只读和解析一次。
- 每个候选只执行一次反向归属，不做 app × item。
- 同路径从规则和通用匹配命中时去重。
- 一个路径关联多个已安装 app 时为 shared。
- 精确 bundle ID、精确 preference/container、program 位于 app bundle 内为 exclusive。
- 仅显示名或 vendor/product 推导为 heuristic。
- 完成后 residuals(for:) 不新增枚举或 FTS。

**Step 2: 运行测试确认失败**

Run: swift test --filter ResidualDiscoverySnapshotBuilderTests

Expected: 新类型不存在。

**Step 3: 扩展残留事实模型**

~~~swift
public enum ResidualOwnership: String, Codable, Sendable {
    case exclusive
    case shared
    case heuristic
    case unknown
}

public struct ResidualEvidence: Sendable, Equatable {
    public let code: String
    public let detail: String
}

public struct ResidualItem: Identifiable, Sendable {
    public let id: UUID
    public let path: String
    public let name: String
    public let size: Int64
    public let fileIdentity: FileIdentity?
    public let ownership: ResidualOwnership
    public let associatedApplicationKeys: Set<ApplicationCatalogKey>
    public let evidence: [ResidualEvidence]

    public var canBulkSelect: Bool {
        ownership == .exclusive && fileIdentity != nil
    }
}
~~~

旧 initializer 默认 ownership 为 unknown，仅用于测试兼容；生产构造点必须显式传 ownership。

ResidualDiscoverySnapshot 保存 residualsByApplicationKey、root mtimes、scannedAt、enumerationMetrics 和不可变候选事实。

**Step 4: 实现浅层发现与一次性反向归属**

- 处理设计文档规定的 14 类标准根，每个根仅枚举直接子项。
- Application Support、Caches、Logs 可额外读一个 vendor 层的直接子项，不递归内部内容。
- Preferences、Containers、Group Containers、Application Scripts、HTTPStorages、WebKit、Saved State、DiagnosticReports 用边界匹配。
- Launch plist 一次解析 Label、Program、ProgramArguments。
- 先从 catalog 构建 bundle/name/executable/vendor/product token 反向表，再遍历候选一次。
- 应用规则与通用 matcher 合并；多 app key 命中强制 shared。
- 所有命中 path 用 TraversalRootPlanner 去重，再经 TraversalSnapshotStore 获取 size/identity。
- 不可读项保留 size 0、identity nil，不能批量选择。
- root mtime、catalog generation、显式 refresh 或卸载完成导致失效；不落盘。

**Step 5: 运行测试**

Run: swift test --filter ResidualDiscoverySnapshotBuilderTests && swift test --filter AppUninstallerResidualMatcherTests

Expected: PASS；枚举次数固定于根数量。

**Step 6: Commit**

Run: git add Sources/MacCleanerCore/Models/AppResidualFiles.swift Sources/MacCleanerCore/Models/ResidualDiscoverySnapshot.swift Sources/MacCleanerCore/Services/ResidualDiscoverySnapshotBuilder.swift Sources/MacCleanerCore/Services/AppResidualMatcher.swift Tests/MacCleanerTests/Services/ResidualDiscoverySnapshotBuilderTests.swift Tests/MacCleanerTests/Services/AppUninstallerResidualMatcherTests.swift && git commit -m "Core: discover app residuals in one session snapshot"

## Task 4: 把卸载服务改为一次完整 Applications 扫描

**Files:**
- Modify: Sources/MacCleanerCore/Services/AppUninstallerService.swift
- Modify: Tests/MacCleanerTests/Services/AppUninstallerServiceTests.swift
- Modify: Tests/MacCleanerAppTests/AppUninstallerRaceTests.swift
- Modify: Tests/MacCleanerAppTests/AppUninstallerSelectionTests.swift
- Create: Tests/MacCleanerTests/Services/ApplicationScanSnapshotTests.swift

**Step 1: 写失败测试**

~~~swift
public enum ApplicationScanEvent: Sendable {
    case discovered(InstalledApp)
    case appSizeUpdated(ApplicationCatalogKey, Int64)
    case associationProgress(completed: Int, total: Int)
}

public struct ApplicationScanSnapshot: Sendable {
    public let catalog: InstalledApplicationCatalog
    public let residuals: ResidualDiscoverySnapshot
    public let startedAt: Date
    public let completedAt: Date
}

public protocol AppUninstalling: Sendable {
    func scanApplications(
        onEvent: (@Sendable (ApplicationScanEvent) -> Void)?
    ) async -> ApplicationScanSnapshot
    func uninstall(app: InstalledApp, residualItems: [ResidualItem]) async -> UninstallReport
}
~~~

断言同一 service 并发 scan 只构建一次；完整 scan 后对 200 个 app 取 residuals 不增加 IO；刷新后才产生新 generation。

**Step 2: 运行测试确认失败**

Run: swift test --filter ApplicationScanSnapshotTests

Expected: 旧接口仍返回 [InstalledApp]。

**Step 3: 重构 AppUninstallerService**

- 注入 ApplicationCatalogStore、ResidualDiscoverySnapshotBuilder、ApplicationAssociationRuleStore 和 TraversalSnapshotStore factory。
- 先发 discovered 事件，再完成 residual snapshot，最终返回 ApplicationScanSnapshot。
- 删除旧 per-app Preferences/LaunchAgents/Group Containers/Crash Reports/nested vendor 重复枚举。
- 保留 findResiduals(for:) 兼容入口：有 snapshot 时纯内存返回；没有时执行一次完整 scan。不能恢复 per-app 扫描。
- 卸载后 invalidate，下次刷新重新扫。
- app bundle 只允许 Applications 根的直接子项或一层分类目录中的 .app；更深层路径拒绝卸载。允许根与身份检查不变。
- 本任务暂时保留当前卸载执行路径，安全删除计划再统一替换；不能降低身份护栏。

**Step 4: 运行测试**

Run: swift test --filter AppUninstallerServiceTests && swift test --filter ApplicationScanSnapshotTests

Expected: PASS。

**Step 5: Commit**

Run: git add Sources/MacCleanerCore/Services/AppUninstallerService.swift Tests/MacCleanerTests/Services/AppUninstallerServiceTests.swift Tests/MacCleanerTests/Services/ApplicationScanSnapshotTests.swift Tests/MacCleanerAppTests/AppUninstallerRaceTests.swift Tests/MacCleanerAppTests/AppUninstallerSelectionTests.swift && git commit -m "Core: scan all application resources in one pass"

## Task 5: 让普通应用缓存基于 catalog 动态归属

**Files:**
- Modify: Sources/MacCleanerCore/Modules/ApplicationCachesModule.swift
- Create: Sources/MacCleanerCore/Services/ApplicationCacheAssociationResolver.swift
- Modify: Sources/MacCleanerCore/Commands/ModuleRegistry.swift
- Modify: Tests/MacCleanerTests/Services/ApplicationCachesTrashTests.swift
- Create: Tests/MacCleanerTests/Modules/ApplicationCachesCatalogTests.swift
- Modify: Tests/MacCleanerTests/Services/CandidateMergerTests.swift

**Step 1: 写失败测试**

覆盖 bundle ID exact、显示名/可执行名 exact、vendor/product 边界、未知缓存保留、com.apple system-managed 标记、低于 50 MiB 仍展示、超过 30 个不截断、开发者模块重复发现只计一次空间。

**Step 2: 运行测试确认失败**

Run: swift test --filter ApplicationCachesCatalogTests

Expected: 当前 hardcoded knownApps、50 MiB 与 prefix(30) 使断言失败。

**Step 3: 实现 resolver 与模块接入**

~~~swift
public enum ApplicationCacheOwnership: Sendable, Equatable {
    case installed(ApplicationCatalogKey, evidence: String)
    case systemManaged(evidence: String)
    case unknown
}
~~~

优先级：bundle ID exact > executable/name exact > vendor/product boundary > system-managed > unknown；不得使用任意 substring。

ApplicationCachesModule：

- 注入 ApplicationCatalogStore 和 homeDirectory。
- directorySizeRoots 为 ~/Library/Caches。
- 每个 direct child 用 context.directoryMeasurement。
- 删除 minDisplaySize、prefix(30) 和 hardcoded knownApps。
- displayName 来自 catalog；unknown 使用真实目录名。
- evidenceTags 加 application-cache、归属依据及 system-managed/unknown。
- 排序只影响显示，不影响完整性。

**Step 4: 运行测试**

Run: swift test --filter ApplicationCachesCatalogTests && swift test --filter ApplicationCachesTrashTests && swift test --filter CandidateMergerTests

Expected: PASS。

**Step 5: Commit**

Run: git add Sources/MacCleanerCore/Modules/ApplicationCachesModule.swift Sources/MacCleanerCore/Services/ApplicationCacheAssociationResolver.swift Sources/MacCleanerCore/Commands/ModuleRegistry.swift Tests/MacCleanerTests/Modules/ApplicationCachesCatalogTests.swift Tests/MacCleanerTests/Services/ApplicationCachesTrashTests.swift Tests/MacCleanerTests/Services/CandidateMergerTests.swift && git commit -m "Core: make application cache discovery catalog driven"

## Task 6: 更新 Applications 页面为扫描后纯内存切换

**Files:**
- Modify: Sources/MacCleanerApp/Features/AppUninstaller/AppUninstallerViewModel.swift
- Modify: Sources/MacCleanerApp/Features/AppUninstaller/AppUninstallerView.swift
- Modify: Tests/MacCleanerAppTests/AppUninstallerRaceTests.swift
- Modify: Tests/MacCleanerAppTests/AppUninstallerSelectionTests.swift
- Create: Tests/MacCleanerTests/ViewModels/AppUninstallerSelectionPolicyTests.swift

**Step 1: 写失败测试**

断言：

- loadApps 的 discovered event 使首个 app 提前出现。
- 完整 snapshot 后切换 200 次不调用 service/findResiduals。
- 旧 generation 事件不能覆盖 refresh。
- 切换 app 从 snapshot 同步更新，不进入 scanningResiduals。
- select-all 只选择 canBulkSelect 的 exclusive + identity。
- shared/heuristic/unknown 可逐项勾选但展示依据。
- 应用搜索只过滤内存 catalog；selectedResidualPaths 默认仍为空。

**Step 2: 运行测试确认失败**

Run: swift test --filter AppUninstallerSelectionPolicyTests

Expected: 当前 ViewModel 仍启动 per-app detached scan 和后台 prefetch。

**Step 3: 简化 ViewModel**

- 删除 AppUninstallerResidualTotalStore、residualPrefetchTask、residualScanTasksByAppID、并发 prefetch 和 UserDefaults 总计缓存。
- 保存当前 ApplicationScanSnapshot；apps 来自 catalog，residualsByAppID 来自 snapshot。
- loadApps 消费 discovered 事件做流式列表；完整 snapshot 到达后一次填 totals。
- selectApp 只做字典读取，不能创建 Task 或访问 service。
- refresh 取消旧 generation；uninstall 完成清空 snapshot 并刷新。
- bulk select 用 item.canBulkSelect；单项选择仍要求 identity。
- 进度文案改为“正在扫描应用关联资源 x/y”，完成后不显示“后台补全”。

**Step 4: 更新 UI 归属展示**

- exclusive：绿色“专属关联”。
- shared：橙色“多个应用共享”。
- heuristic：黄色“名称推测”。
- unknown：灰色“归属未知”。

shared/heuristic/unknown 的 evidence 放副标题或帮助提示，不默认选择。

**Step 5: 运行 App 测试**

Run: xcodebuild test -project MacCleaner.xcodeproj -scheme MacCleanerApp -destination 'platform=macOS'

Expected: PASS。

**Step 6: Commit**

Run: git add Sources/MacCleanerApp/Features/AppUninstaller/AppUninstallerViewModel.swift Sources/MacCleanerApp/Features/AppUninstaller/AppUninstallerView.swift Tests/MacCleanerAppTests/AppUninstallerRaceTests.swift Tests/MacCleanerAppTests/AppUninstallerSelectionTests.swift Tests/MacCleanerTests/ViewModels/AppUninstallerSelectionPolicyTests.swift && git commit -m "App: make application switching instant after scan"

## Task 7: 添加 CleanMyMac 风格体验基准与完整验证

**Files:**
- Modify: Benchmarks/MacCleanerBenchmarks/main.swift
- Create: Tests/MacCleanerTests/Services/ApplicationScanningPerformanceContractTests.swift
- Modify: README.md

**Step 1: 增加 applications benchmark suite**

生成 200 个 synthetic app bundle 与 5,000 个残留条目，固定 seed，输出：

~~~json
{"suite":"applications","apps":200,"residual_entries":5000,"first_app_ms":85.2,"complete_ms":910.7,"switch_p95_ms":0.08,"root_enumerations":14,"launch_plist_reads":250,"fts_entries":37,"stable_results":true}
~~~

所有机器的正确性门槛：

- stable_results true。
- root_enumerations 等于标准根数且不随 app 数增加。
- launch_plist_reads 等于 plist 数。
- scan 后 200 次切换新增枚举/FTS 为 0。
- 200 个 app 与 unknown residual 均未丢失。

固定基准机 Release 门槛：

- first_app_ms <= 200。
- complete_ms <= 2,000。
- switch_p95_ms <= 16。

仅在 MAC_CLEANER_FIXED_BENCHMARK=1 时启用时间硬门槛；其他机器仍报告时间并执行计数门槛。

**Step 2: 运行基准**

Run: swift run -c release MacCleanerBenchmarks --suite applications

Expected: exit 0 并打印完整计数。

**Step 3: 新鲜验证**

Run: swift build

Run: swift test

Run: xcodegen generate && xcodebuild test -project MacCleaner.xcodeproj -scheme MacCleanerApp -destination 'platform=macOS'

Expected: 全部 exit 0；不执行真实卸载。

**Step 4: Commit**

Run: git add Benchmarks/MacCleanerBenchmarks/main.swift Tests/MacCleanerTests/Services/ApplicationScanningPerformanceContractTests.swift README.md && git commit -m "Benchmarks: enforce fast application scanning"
