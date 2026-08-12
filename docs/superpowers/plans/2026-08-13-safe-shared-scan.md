# Safe Shared Scan Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Prevent unsafe automatic cleanup selection and replace repeated standard-module directory traversals with a session-scoped, single-pass directory-size snapshot that cuts deterministic benchmark entry visits by at least 50% without changing sizes.

**Architecture:** `CleanableItem` carries a conservative local selection eligibility that is independent of AI facts. Standard modules declare exact directory-size roots; `ScanCoordinator` plans non-overlapping roots and creates one shared `TraversalSnapshotStore`, while `ScanContext` routes size queries to an FTS-built bottom-up snapshot or the existing scanner fallback. Large-file and duplicate-file modules retain their specialized algorithms.

**Tech Stack:** Swift 5.9, Swift Concurrency actors/tasks, POSIX `fts`, Swift Testing, SwiftUI, Swift Package Manager, XcodeGen/Xcode test target.

## Global Constraints

- macOS deployment target remains 14.0 and no new package dependency is added.
- User-facing strings remain Simplified Chinese.
- New behavior is implemented with a failing Swift Testing test before production code.
- Candidate sizes remain allocated bytes based on `st_blocks * 512`; symlinks are not followed and hard links are deduplicated within one traversal root.
- AI output never changes local automatic-selection eligibility.
- Homebrew Cellar paths are neither scanned nor allowed as direct deletion roots.
- Snapshot state exists for one scan session only; no FSEvents or persistent index is introduced.
- Large-file and duplicate-file scanners keep their existing traversal algorithms.
- Synthetic benchmark sizes must match the legacy scanner exactly and entry visits must fall by at least 50%.

---

## File Responsibility Map

| File | Responsibility after this change |
|---|---|
| `Sources/MacCleanerCore/Models/CleanupSelectionEligibility.swift` | Stable raw-value model for local automatic-selection eligibility. |
| `Sources/MacCleanerCore/Models/CleanableItem.swift` | Preserve eligibility through construction and identity snapshots. |
| `Sources/MacCleanerCore/Models/DirectorySizeMeasurement.swift` | Allocated bytes and traversal counters for one legacy size scan. |
| `Sources/MacCleanerCore/Models/TraversalSnapshot.swift` | Immutable bottom-up size snapshot and session metrics values. |
| `Sources/MacCleanerCore/Services/TraversalRootPlanner.swift` | Normalize and remove only true descendant roots. |
| `Sources/MacCleanerCore/Services/TraversalSnapshotBuilder.swift` | Build one root snapshot with a single gated FTS traversal. |
| `Sources/MacCleanerCore/Services/TraversalSnapshotStore.swift` | Deduplicate concurrent snapshot builds, serve sizes, track fallback metrics and cancel work. |
| `Sources/MacCleanerCore/Models/ScanContext.swift` | Expose shared async directory-size queries to modules. |
| `Sources/MacCleanerCore/Protocols/CleanerModule.swift` | Let modules declare roots with a default empty implementation. |
| `Sources/MacCleanerCore/Services/ScanCoordinator.swift` | Plan roots, own the session store, publish final traversal metrics and cancel shared work. |
| `Sources/MacCleanerCore/Services/DiskScanner.swift` | Keep compatibility APIs and add a measured throwing traversal entry point. |
| Standard module files | Declare exact roots, use `ScanContext` sizes, and explicitly classify candidates. |
| `Sources/MacCleanerApp/Components/CleanupCopy.swift` | Centralize the changed summary, bulk-selection and eligibility labels. |
| Result/scan SwiftUI files | Display honest occupancy copy and review status. |
| `Benchmarks/MacCleanerBenchmarks/` | Preserve search benchmark and add deterministic legacy-vs-snapshot work benchmark. |

---

### Task 1: Add Conservative Selection Eligibility

**Files:**
- Create: `Sources/MacCleanerCore/Models/CleanupSelectionEligibility.swift`
- Modify: `Sources/MacCleanerCore/Models/CleanableItem.swift`
- Modify: `Sources/MacCleanerCore/Models/CleanupSelectionPolicy.swift`
- Modify: `Sources/MacCleanerCore/Services/CandidateMerger.swift`
- Modify: `Tests/MacCleanerTests/ViewModels/ResultsViewModelTests.swift`
- Modify: `Tests/MacCleanerTests/Models/CleanupSelectionPolicyTests.swift`
- Modify: `Tests/MacCleanerTests/Services/CandidateMergerTests.swift`

**Interfaces:**
- Produces: `CleanupSelectionEligibility`, `CleanableItem.selectionEligibility`, `CleanupSelectionPolicy.isEligibleForAutomaticSelection(_:)`, and `CleanupSelectionPolicy.selectAll(from:)`.
- Consumers: all standard modules, `ResultsViewModel`, CLI JSON and eligibility UI in later tasks.

- [ ] **Step 1: Write failing model, merge and selection tests**

Add focused expectations:

```swift
@Test("事实初始化器默认要求人工审阅")
func defaultEligibilityRequiresReview() {
    let item = CleanableItem(path: "/tmp/cache", displayName: "cache", size: 1, category: .developerCaches)
    #expect(item.selectionEligibility == .reviewRequired)
}

@Test("重复候选合并采用更保守的选择资格")
func mergeKeepsReviewRequirement() {
    let safe = CleanableItem.fixture(
        path: "/tmp/cache", selectionEligibility: .safeToAutoSelect
    )
    let review = CleanableItem.fixture(
        path: "/tmp/cache", module: .applicationCaches,
        selectionEligibility: .reviewRequired
    )
    let merged = CandidateMerger().merge([safe, review])
    #expect(merged.count == 1)
    #expect(merged.first?.selectionEligibility == .reviewRequired)
}

@Test("全选只返回有身份的非符号链接安全项")
func selectAllUsesDeterministicEligibility() {
    let safe = CleanableItem.fixture(path: "/tmp/safe", selectionEligibility: .safeToAutoSelect)
    let review = CleanableItem.fixture(path: "/tmp/review", selectionEligibility: .reviewRequired)
    let missingIdentity = CleanableItem.fixture(
        path: "/tmp/missing", selectionEligibility: .safeToAutoSelect, withIdentity: false
    )
    let link = CleanableItem.fixture(
        path: "/tmp/link", kind: .symbolicLink,
        selectionEligibility: .safeToAutoSelect
    )
    #expect(CleanupSelectionPolicy.selectAll(from: [safe, review, missingIdentity, link]) == [safe.id])
}
```

Extend the test fixture with `selectionEligibility: CleanupSelectionEligibility = .reviewRequired`.

- [ ] **Step 2: Run the focused tests and verify RED**

Run:

```bash
swift test --filter 'CleanableItemFactsTests|CleanupSelectionPolicyTests|CandidateMergerTests'
```

Expected: compilation fails because `CleanupSelectionEligibility`, `selectionEligibility` and the new selection API do not exist.

- [ ] **Step 3: Implement the minimal eligibility model and preservation rules**

Create:

```swift
public enum CleanupSelectionEligibility: String, Codable, Sendable {
    case safeToAutoSelect = "safe_to_auto_select"
    case reviewRequired = "review_required"
}
```

Add `selectionEligibility` to both `CleanableItem` initializers with a public default of `.reviewRequired`. Pass it through `withFileIdentity`, `withRecordedSnapshot`, and every complete-copy initializer call. In `CandidateMerger.mergeGroup`, set:

```swift
let selectionEligibility: CleanupSelectionEligibility = group.allSatisfy {
    $0.selectionEligibility == .safeToAutoSelect
} ? .safeToAutoSelect : .reviewRequired
```

Centralize automatic selection:

```swift
public static func isEligibleForAutomaticSelection(_ item: CleanableItem) -> Bool {
    guard item.selectionEligibility == .safeToAutoSelect,
          let identity = item.fileIdentity
    else { return false }
    return identity.kind != .symbolicLink
}

public static func selectAll(from items: [CleanableItem]) -> Set<UUID> {
    Set(items.lazy.filter(isEligibleForAutomaticSelection).map(\.id))
}
```

- [ ] **Step 4: Run RED tests again and verify GREEN**

Run the Step 2 command. Expected: all selected suites pass with no failures.

- [ ] **Step 5: Commit the safety model**

```bash
git add Sources/MacCleanerCore/Models/CleanupSelectionEligibility.swift Sources/MacCleanerCore/Models/CleanableItem.swift Sources/MacCleanerCore/Models/CleanupSelectionPolicy.swift Sources/MacCleanerCore/Services/CandidateMerger.swift Tests/MacCleanerTests/ViewModels/ResultsViewModelTests.swift Tests/MacCleanerTests/Models/CleanupSelectionPolicyTests.swift Tests/MacCleanerTests/Services/CandidateMergerTests.swift
git commit -m "Core: classify automatic cleanup selection"
```

---

### Task 2: Remove Homebrew Cellar from Scan and Delete Boundaries

**Files:**
- Modify: `Sources/MacCleanerCore/Modules/DeveloperCachesModule.swift`
- Modify: `Sources/MacCleanerCore/Services/DeletionPolicyCatalog.swift`
- Modify: `Tests/MacCleanerTests/Modules/DeveloperCachesExtendedTests.swift`
- Modify: `Tests/MacCleanerTests/Services/DeletionPolicyTests.swift`

**Interfaces:**
- Produces: `DeveloperCachesModule.homebrewCacheRoots(home:)` as the single source of Homebrew scan roots.
- Consumers: Task 5 uses the same roots for snapshot declarations and safe classification.

- [ ] **Step 1: Write failing boundary tests**

Use a temporary home and assert the root catalog exactly:

```swift
@Test("Homebrew 扫描根只包含用户缓存")
func homebrewRootsExcludeCellar() {
    #expect(DeveloperCachesModule.homebrewCacheRoots(home: "/tmp/home") == [
        "/tmp/home/Library/Caches/Homebrew"
    ])
}

@Test("开发缓存删除策略不允许 Cellar")
func developerPolicyExcludesCellar() {
    let roots = DeletionPolicyCatalog(home: "/tmp/home").policy(for: .developerCaches).allowedRoots
    #expect(!roots.contains("/usr/local/Cellar"))
    #expect(!roots.contains("/opt/homebrew/Cellar"))
    #expect(roots.contains("/tmp/home/Library/Caches/Homebrew"))
}
```

- [ ] **Step 2: Run focused tests and verify RED**

Run:

```bash
swift test --filter 'DeveloperCachesExtendedTests|DeletionPolicy'
```

Expected: the root helper is missing and the deletion policy still contains both Cellar roots.

- [ ] **Step 3: Remove Cellar behavior**

Add the internal helper:

```swift
static func homebrewCacheRoots(home: String) -> [String] {
    ["\(home)/Library/Caches/Homebrew"]
}
```

Use it from `isAvailable()` and `scanHomebrew`; delete the complete old-version Cellar enumeration loop. Remove `/usr/local/Cellar` and `/opt/homebrew/Cellar` from `DeletionPolicyCatalog`.

- [ ] **Step 4: Re-run boundary tests and verify GREEN**

Run the Step 2 command. Expected: all selected tests pass.

- [ ] **Step 5: Commit the Homebrew boundary**

```bash
git add Sources/MacCleanerCore/Modules/DeveloperCachesModule.swift Sources/MacCleanerCore/Services/DeletionPolicyCatalog.swift Tests/MacCleanerTests/Modules/DeveloperCachesExtendedTests.swift Tests/MacCleanerTests/Services/DeletionPolicyTests.swift
git commit -m "Core: stop deleting Homebrew Cellar"
```

---

### Task 3: Build the Measured Single-Pass Snapshot Core

**Files:**
- Create: `Sources/MacCleanerCore/Models/DirectorySizeMeasurement.swift`
- Create: `Sources/MacCleanerCore/Models/TraversalSnapshot.swift`
- Create: `Sources/MacCleanerCore/Services/TraversalRootPlanner.swift`
- Create: `Sources/MacCleanerCore/Services/TraversalSnapshotBuilder.swift`
- Create: `Sources/MacCleanerCore/Services/TraversalSnapshotStore.swift`
- Modify: `Sources/MacCleanerCore/Services/DiskScanner.swift`
- Create: `Tests/MacCleanerTests/Services/TraversalRootPlannerTests.swift`
- Create: `Tests/MacCleanerTests/Services/TraversalSnapshotTests.swift`
- Create: `Tests/MacCleanerTests/Services/TraversalSnapshotStoreTests.swift`

**Interfaces:**
- Produces: `DiskScanner.directoryMeasurementAsync(at:)`, `TraversalRootPlanner.plan(_:)`, `FTSTraversalSnapshotBuilder.build(root:)`, `TraversalSnapshotStore.directorySize(at:)`, `metrics()` and `cancelAll()`.
- Consumers: `ScanContext` and `ScanCoordinator` in Task 4; benchmark in Task 8.

- [ ] **Step 1: Write failing root-planning tests**

Cover duplicate, parent/child, siblings and component-boundary prefixes:

```swift
@Test("只删除真实后代根而不合并兄弟或字符串前缀")
func plansOnlyTrueDescendants() {
    let planned = TraversalRootPlanner.plan([
        "/tmp/cache", "/tmp/cache/npm", "/tmp/cache2", "/tmp/cache", "/tmp/a", "/tmp/b"
    ])
    #expect(planned == ["/tmp/a", "/tmp/b", "/tmp/cache", "/tmp/cache2"])
}
```

- [ ] **Step 2: Write failing FTS snapshot tests**

Create a temporary three-level tree with a regular file, empty directory, hard link and symlink. Compare snapshot queries to legacy measurements and assert one snapshot traversal:

```swift
let legacyRoot = try await DiskScanner().directoryMeasurementAsync(at: fixture.root)
let snapshot = try await FTSTraversalSnapshotBuilder().build(root: fixture.root)
#expect(snapshot.allocatedBytesByPath[fixture.root] == legacyRoot.allocatedBytes)
#expect(snapshot.allocatedBytesByPath[fixture.child] == fixture.expectedChildBytes)
#expect(snapshot.visitedEntryCount > 0)
```

- [ ] **Step 3: Write failing Store deduplication, fallback and cancellation tests**

Inject an actor-backed `TraversalSnapshotBuilding` fake. Two concurrent descendant queries must call the builder once. A throwing builder must increment `fallbackCount` and match `DiskScanner`; `cancelAll()` must cancel an in-flight blocking builder and surface `CancellationError`.

- [ ] **Step 4: Run snapshot tests and verify RED**

Run:

```bash
swift test --filter 'TraversalRootPlannerTests|TraversalSnapshotTests|TraversalSnapshotStoreTests'
```

Expected: compilation fails because all new snapshot interfaces are missing.

- [ ] **Step 5: Implement measured legacy traversal**

Create:

```swift
public struct DirectorySizeMeasurement: Sendable, Equatable {
    public let allocatedBytes: Int64
    public let visitedEntryCount: Int
    public let unreadableEntryCount: Int
}
```

Refactor `DiskScanner.ftsDirectorySize` into a throwing measurement method. Count every `fts_read` result as visited; count `FTS_DNR`, `FTS_ERR` and `FTS_NS` as unreadable. Preserve `directorySize` and `directorySizeAsync` as compatibility wrappers returning `allocatedBytes` or zero.

- [ ] **Step 6: Implement root planner and immutable snapshot values**

`TraversalRootPlanner.plan(_:)` normalizes via `POSIXFileMetadataProvider.normalized`, sorts by component count then lexical order, and rejects a candidate only when:

```swift
candidate == ancestor || candidate.hasPrefix(ancestor + "/")
```

Define `TraversalSnapshot`, `TraversalMetrics` and `TraversalSnapshotError.openFailed(String)` with public read-only fields described in the design spec.

- [ ] **Step 7: Implement the bottom-up FTS builder**

Use the same frame algorithm as `DiskTreeBuilder`: push `(path, size)` on `FTS_D`, add unique file allocated bytes to the last frame, store the frame and propagate it on `FTS_DP`. Run the closure through `FTSTraversalGate.withPermit`, check cancellation each iteration, and never follow symlinks.

- [ ] **Step 8: Implement Store task sharing and fallback**

Use an actor dictionary `[String: Task<TraversalSnapshot, Error>]`. Resolve a query to the most specific planned ancestor, create one task if absent, and reuse it otherwise. Check cancellation before and after awaiting. On root build failure other than cancellation, increment fallback metrics and call `DiskScanner.directoryMeasurementAsync(at:)`. `cancelAll()` cancels and clears every in-flight task.

- [ ] **Step 9: Run snapshot tests and verify GREEN**

Run the Step 4 command. Expected: all snapshot suites pass and the FTS gate peak remains within its existing limit.

- [ ] **Step 10: Commit the snapshot core**

```bash
git add Sources/MacCleanerCore/Models/DirectorySizeMeasurement.swift Sources/MacCleanerCore/Models/TraversalSnapshot.swift Sources/MacCleanerCore/Services/TraversalRootPlanner.swift Sources/MacCleanerCore/Services/TraversalSnapshotBuilder.swift Sources/MacCleanerCore/Services/TraversalSnapshotStore.swift Sources/MacCleanerCore/Services/DiskScanner.swift Tests/MacCleanerTests/Services/TraversalRootPlannerTests.swift Tests/MacCleanerTests/Services/TraversalSnapshotTests.swift Tests/MacCleanerTests/Services/TraversalSnapshotStoreTests.swift
git commit -m "Core: add shared traversal snapshots"
```

---

### Task 4: Route Module Size Queries Through One Scan Context

**Files:**
- Modify: `Sources/MacCleanerCore/Protocols/CleanerModule.swift`
- Modify: `Sources/MacCleanerCore/Models/ScanContext.swift`
- Modify: `Sources/MacCleanerCore/Services/ScanCoordinator.swift`
- Modify: `Tests/MacCleanerTests/Services/ScanCoordinatorTests.swift`
- Create: `Tests/MacCleanerTests/Services/ScanContextDirectorySizeTests.swift`

**Interfaces:**
- Produces: `CleanerModule.directorySizeRoots`, `ScanContext.directorySize(at:)`, `directorySizes(at:)`, `traversalMetrics()`, and `ScanCoordinator.onTraversalMetrics`.
- Consumers: eight standard modules in Tasks 5 and 6.

- [ ] **Step 1: Write failing context and coordinator tests**

Add a fixture module that declares a shared parent root and queries one descendant. Assert two modules receive the same Store identity, their concurrent queries cause one traversal, and coordinator result order is unchanged. Add cancellation coverage that starts a blocking snapshot, cancels `scan()`, and observes the shared builder cancellation.

- [ ] **Step 2: Run focused tests and verify RED**

Run:

```bash
swift test --filter 'ScanCoordinatorTests|ScanContextDirectorySizeTests'
```

Expected: `directorySizeRoots`, context size methods and traversal callback are missing.

- [ ] **Step 3: Add module root declaration with compatibility default**

Add to the protocol and extension:

```swift
var directorySizeRoots: [String] { get }

public extension CleanerModule {
    var directorySizeRoots: [String] { [] }
}
```

- [ ] **Step 4: Add Store-backed context queries**

Extend `ScanContext.init` with a shared Store defaulting to an empty planned-root Store. Implement throwing single and batch queries with `withThrowingTaskGroup`; do not use `try?`, because cancellation must propagate.

- [ ] **Step 5: Make coordinator own and cancel the session Store**

Plan `modules.flatMap(\.directorySizeRoots)`, create one Store, inject it into one shared context, and wrap scan work with `withTaskCancellationHandler`. The cancellation handler launches `store.cancelAll()`. After successful collection, invoke an optional `@Sendable (TraversalMetrics) -> Void` callback exactly once.

- [ ] **Step 6: Re-run context/coordinator tests and verify GREEN**

Run the Step 2 command. Expected: all selected suites pass.

- [ ] **Step 7: Commit context integration**

```bash
git add Sources/MacCleanerCore/Protocols/CleanerModule.swift Sources/MacCleanerCore/Models/ScanContext.swift Sources/MacCleanerCore/Services/ScanCoordinator.swift Tests/MacCleanerTests/Services/ScanCoordinatorTests.swift Tests/MacCleanerTests/Services/ScanContextDirectorySizeTests.swift
git commit -m "Core: share directory snapshots per scan"
```

---

### Task 5: Migrate Cache-Oriented Standard Modules

**Files:**
- Modify: `Sources/MacCleanerCore/Modules/ApplicationCachesModule.swift`
- Modify: `Sources/MacCleanerCore/Modules/DeveloperCachesModule.swift`
- Modify: `Sources/MacCleanerCore/Modules/AIToolCachesModule.swift`
- Modify: `Sources/MacCleanerCore/Modules/DockerModule.swift`
- Modify: `Tests/MacCleanerTests/Modules/DeveloperCachesExtendedTests.swift`
- Modify: `Tests/MacCleanerTests/Modules/DockerModuleTests.swift`
- Create: `Tests/MacCleanerTests/Modules/SharedSnapshotCacheModuleTests.swift`

**Interfaces:**
- Consumes: Task 4 context size APIs and Task 1 eligibility.
- Produces: deterministic roots and eligibility classifications for application, developer, AI and Docker candidates.

- [ ] **Step 1: Add failing temporary-home parity and classification tests**

Update constructors lacking injection to accept `homeDirectory: URL? = nil`. Build deterministic temporary roots and assert candidate path, allocated size and eligibility. Required matrix:

| Candidate | Eligibility |
|---|---|
| `~/Library/Caches/*` application candidate | `safeToAutoSelect` |
| package-manager/cache/build paths | `safeToAutoSelect` |
| AI `cachePaths` | `safeToAutoSelect` |
| AI `dataPaths` | `reviewRequired` |
| Docker buildx/app cache | `safeToAutoSelect` |
| Docker virtual disk/log | `reviewRequired` |

Record Store metrics and assert an application-cache parent plus nested developer/AI/Docker queries perform one root traversal.

- [ ] **Step 2: Run cache-module tests and verify RED**

Run:

```bash
swift test --filter 'DeveloperCachesExtendedTests|DockerModuleTests|SharedSnapshotCacheModuleTests'
```

Expected: constructors, roots or classifications are missing and modules still use direct scanner size calls.

- [ ] **Step 3: Declare exact roots**

Application caches declares `~/Library/Caches`. Developer caches declares only its existing cache roots; descendants under `~/Library/Caches` are absorbed only when that parent module is selected. AI tools declare `cachePaths + dataPaths`. Docker declares buildx, app-cache and log roots; the virtual disk remains a direct file metadata lookup.

- [ ] **Step 4: Convert size helpers to async context queries**

Replace every `scanner.directorySize`/`directorySizesBatch` call in these modules with `try await context.directorySize(at:)` or `directorySizes(at:)`. Convert helper signatures to `async throws`, propagate cancellation, and replace task-group `try?` swallowing with throwing task groups so cancelled scans cannot publish partial results.

- [ ] **Step 5: Apply explicit eligibility**

Pass `.safeToAutoSelect` only for rows marked safe in the table. Leave other constructors at the conservative default. Keep candidate paths, display names, thresholds and source tags unchanged.

- [ ] **Step 6: Re-run cache-module tests and verify GREEN**

Run the Step 2 command plus:

```bash
rg -n 'scanner\.directorySize|directorySizesBatch' Sources/MacCleanerCore/Modules/ApplicationCachesModule.swift Sources/MacCleanerCore/Modules/DeveloperCachesModule.swift Sources/MacCleanerCore/Modules/AIToolCachesModule.swift Sources/MacCleanerCore/Modules/DockerModule.swift
```

Expected: tests pass and `rg` returns no size traversal calls in the four migrated modules.

- [ ] **Step 7: Commit cache-module migration**

```bash
git add Sources/MacCleanerCore/Modules/ApplicationCachesModule.swift Sources/MacCleanerCore/Modules/DeveloperCachesModule.swift Sources/MacCleanerCore/Modules/AIToolCachesModule.swift Sources/MacCleanerCore/Modules/DockerModule.swift Tests/MacCleanerTests/Modules/DeveloperCachesExtendedTests.swift Tests/MacCleanerTests/Modules/DockerModuleTests.swift Tests/MacCleanerTests/Modules/SharedSnapshotCacheModuleTests.swift
git commit -m "Core: migrate cache modules to shared snapshots"
```

---

### Task 6: Migrate Platform and Log Standard Modules

**Files:**
- Modify: `Sources/MacCleanerCore/Modules/XcodeModule.swift`
- Modify: `Sources/MacCleanerCore/Modules/AndroidSDKModule.swift`
- Modify: `Sources/MacCleanerCore/Modules/IOSSimulatorsModule.swift`
- Modify: `Sources/MacCleanerCore/Modules/SystemLogsModule.swift`
- Modify: `Tests/MacCleanerTests/Modules/XcodeModuleEnhancedTests.swift`
- Modify: `Tests/MacCleanerTests/Modules/AndroidSDKModuleTests.swift`
- Modify: `Tests/MacCleanerTests/Modules/IOSSimulatorsModuleTests.swift`
- Modify: `Tests/MacCleanerTests/Modules/SystemLogsModuleTests.swift`
- Create: `Tests/MacCleanerTests/Modules/SharedSnapshotPlatformModuleTests.swift`

**Interfaces:**
- Consumes: Task 4 context size APIs and Task 1 eligibility.
- Produces: all standard modules free of direct directory-size traversals.

- [ ] **Step 1: Add failing temporary-root parity and classification tests**

Inject `homeDirectory` and environment where missing. Assert:

| Candidate | Eligibility |
|---|---|
| Xcode DerivedData/CoreSimulator Caches | `safeToAutoSelect` |
| Archives/DeviceSupport | `reviewRequired` |
| Android `.gradle/caches` and `.android/cache` | `safeToAutoSelect` |
| Android SDK versions, system images and AVD | `reviewRequired` |
| iOS simulator devices/runtimes | `reviewRequired` |
| user/system diagnostic logs | `reviewRequired` |

For each module, compare expected paths and sizes in the deterministic fixture and assert planned roots do not expand beyond paths the legacy module scanned.

- [ ] **Step 2: Run platform-module tests and verify RED**

Run:

```bash
swift test --filter 'XcodeModuleEnhancedTests|AndroidSDKModuleTests|IOSSimulatorsModuleTests|SystemLogsModuleTests|SharedSnapshotPlatformModuleTests'
```

Expected: injected homes/roots or eligibility expectations are absent.

- [ ] **Step 3: Declare roots and migrate all size queries**

Use exact roots: Xcode DerivedData/Archives/DeviceSupport/CoreSimulator Caches; discovered Android SDK subroots plus `.gradle/caches`, `.android/avd`, `.android/cache`; CoreSimulator Devices and Profiles/Runtimes; and only the log roots already enumerated by `SystemLogsModule`. Convert sync helpers to `async throws` and route all directory sizes through context.

- [ ] **Step 4: Apply the platform eligibility matrix**

Explicitly set only cache rows to `.safeToAutoSelect`; retain `.reviewRequired` for installed components, archives, simulators and logs.

- [ ] **Step 5: Re-run platform tests and verify GREEN**

Run the Step 2 command, then:

```bash
rg -n 'DiskScanner\(\)\.directorySize|scanner\.directorySize|directorySizesBatch' Sources/MacCleanerCore/Modules/XcodeModule.swift Sources/MacCleanerCore/Modules/AndroidSDKModule.swift Sources/MacCleanerCore/Modules/IOSSimulatorsModule.swift Sources/MacCleanerCore/Modules/SystemLogsModule.swift
```

Expected: tests pass and `rg` returns no direct size traversal calls.

- [ ] **Step 6: Commit platform-module migration**

```bash
git add Sources/MacCleanerCore/Modules/XcodeModule.swift Sources/MacCleanerCore/Modules/AndroidSDKModule.swift Sources/MacCleanerCore/Modules/IOSSimulatorsModule.swift Sources/MacCleanerCore/Modules/SystemLogsModule.swift Tests/MacCleanerTests/Modules/XcodeModuleEnhancedTests.swift Tests/MacCleanerTests/Modules/AndroidSDKModuleTests.swift Tests/MacCleanerTests/Modules/IOSSimulatorsModuleTests.swift Tests/MacCleanerTests/Modules/SystemLogsModuleTests.swift Tests/MacCleanerTests/Modules/SharedSnapshotPlatformModuleTests.swift
git commit -m "Core: migrate platform modules to shared snapshots"
```

---

### Task 7: Expose Honest Selection and Occupancy Semantics

**Files:**
- Create: `Sources/MacCleanerApp/Components/CleanupCopy.swift`
- Modify: `Sources/MacCleanerApp/Features/Results/ResultsViewModel.swift`
- Modify: `Sources/MacCleanerApp/Features/Results/ResultsView.swift`
- Modify: `Sources/MacCleanerApp/Features/Results/ItemRowView.swift`
- Modify: `Sources/MacCleanerApp/Features/Scan/ScanSummaryView.swift`
- Modify: `Sources/MacCleanerApp/Features/Scan/ScanView.swift`
- Modify: `Sources/MacCleanerCLI/Commands/ScanCommand.swift`
- Create: `Tests/MacCleanerAppTests/CleanupSelectionViewModelTests.swift`
- Create: `Tests/MacCleanerAppTests/CleanupCopyTests.swift`

**Interfaces:**
- Consumes: Task 1 selection policy and eligibility raw value.
- Produces: safe-only bulk selection, visible review badges, honest copy and JSON eligibility facts.

- [ ] **Step 1: Write failing app selection and copy tests**

Create a `ResultsViewModel` with one safe item, one review item and one safe symlink. Assert global and module bulk selection choose only the first; individual toggle can still select the review item. Assert centralized copy constants:

```swift
#expect(CleanupCopy.discoveredSpace == "发现占用空间")
#expect(CleanupCopy.selectAllSafe == "全选安全项")
#expect(CleanupCopy.label(for: .reviewRequired) == "需审阅")
#expect(CleanupCopy.label(for: .safeToAutoSelect) == "可安全选择")
```

- [ ] **Step 2: Run App tests and verify RED**

Run:

```bash
xcodebuild test -project MacCleaner.xcodeproj -scheme MacCleanerApp -destination 'platform=macOS' -only-testing:MacCleanerAppTests/CleanupSelectionViewModelTests -only-testing:MacCleanerAppTests/CleanupCopyTests
```

Expected: new copy type and safe-only bulk behavior are missing.

- [ ] **Step 3: Use the core selection policy in ResultsViewModel**

Replace the local `isLocallyExecutable` bulk predicate with `CleanupSelectionPolicy.isEligibleForAutomaticSelection`. Both `toggleModule` and `selectAllEligible` use the same policy. Keep `toggleItem` unchanged so an explicit user choice can select a review item; final deletion guards still apply.

Add `automaticallySelectableItems(for:)` and derive the module button's selected state from that subset rather than `result.items.count`; otherwise a module containing review rows could never enter its “取消选择” state.

- [ ] **Step 4: Update copy and eligibility presentation**

Use `CleanupCopy` in scan-in-progress, scan-summary and results-header strings. Rename global bulk action to “全选安全项” and module action to “全选安全项/取消选择”. Add a compact text badge next to each item name using `CleanupCopy.label(for:)`; do not change AI status rendering or layout hierarchy.

- [ ] **Step 5: Add eligibility to CLI JSON**

Add:

```swift
"selectionEligibility": item.selectionEligibility.rawValue
```

Keep the field factual and do not add AI risk/recommendation fields.

- [ ] **Step 6: Re-run App tests and verify GREEN**

Run the Step 2 command. Expected: both App test suites pass.

- [ ] **Step 7: Commit UI and CLI semantics**

```bash
git add Sources/MacCleanerApp/Components/CleanupCopy.swift Sources/MacCleanerApp/Features/Results/ResultsViewModel.swift Sources/MacCleanerApp/Features/Results/ResultsView.swift Sources/MacCleanerApp/Features/Results/ItemRowView.swift Sources/MacCleanerApp/Features/Scan/ScanSummaryView.swift Sources/MacCleanerApp/Features/Scan/ScanView.swift Sources/MacCleanerCLI/Commands/ScanCommand.swift Tests/MacCleanerAppTests/CleanupSelectionViewModelTests.swift Tests/MacCleanerAppTests/CleanupCopyTests.swift
git commit -m "App: distinguish safe cleanup from occupancy"
```

---

### Task 8: Add Deterministic Scan Work Benchmark and Metrics Output

**Files:**
- Create: `Benchmarks/MacCleanerBenchmarks/ScanTraversalBenchmark.swift`
- Modify: `Benchmarks/MacCleanerBenchmarks/main.swift`
- Modify: `Sources/MacCleanerCLI/Commands/ScanCommand.swift`
- Modify: `Sources/MacCleanerApp/Features/Scan/ScanViewModel.swift`

**Interfaces:**
- Consumes: measured legacy scanner, root planner, Store metrics and module `scanDuration`.
- Produces: deterministic two-line JSON benchmark and diagnostic scan metrics without a machine-specific duration gate.

- [ ] **Step 1: Run the current benchmark and verify the scan acceptance output is RED**

Run:

```bash
swift run -c release MacCleanerBenchmarks
```

Expected RED evidence: the executable prints only the existing search JSON and has no `legacy_entries`, `snapshot_entries`, `entry_reduction_ratio` or `sizes_equal` output, so it cannot enforce the approved scan gate.

- [ ] **Step 2: Implement reusable deterministic benchmark scenario**

In `ScanTraversalBenchmark.swift`, build a fixed temporary tree with overlapping queries `root/a`, `root/a/deep`, `root/b`, and `root`. Sum `visitedEntryCount` for legacy calls, then query the shared Store. Calculate:

```swift
let reduction = 1.0 - Double(snapshotEntries) / Double(legacyEntries)
```

Define `ScanTraversalBenchmarkResult: Codable` with exactly:

```swift
let legacyTraversals: Int
let snapshotTraversals: Int
let legacyEntries: Int
let snapshotEntries: Int
let entryReductionRatio: Double
let sizesEqual: Bool
```

Create the fixture with `FileManager`, run legacy measurements and Store queries, and remove the fixture with `defer`.

- [ ] **Step 3: Extend benchmark executable gates**

Keep the current search JSON and exit rule. Print the scan result as a second JSON line. Exit nonzero when sizes differ, reduction is below 0.50, or snapshot traversals exceed planned roots.

- [ ] **Step 4: Log real scan metrics without a hard duration threshold**

CLI JSON adds module `scanDuration`. App and non-JSON CLI use `onTraversalMetrics` to log planned roots, traversals, visited entries, fallback count and traversal duration after a scan. Do not display developer metrics in the primary UI.

- [ ] **Step 5: Verify benchmark GREEN in Release**

Run:

```bash
swift run -c release MacCleanerBenchmarks
```

Expected: executable exits 0; search `p95_ms <= 100`, stable order is true, sizes are equal and scan entry reduction is at least 0.50.

- [ ] **Step 6: Commit performance gates**

```bash
git add Benchmarks/MacCleanerBenchmarks/ScanTraversalBenchmark.swift Benchmarks/MacCleanerBenchmarks/main.swift Sources/MacCleanerCLI/Commands/ScanCommand.swift Sources/MacCleanerApp/Features/Scan/ScanViewModel.swift
git commit -m "Benchmarks: gate shared scan traversal work"
```

---

### Task 9: Remove Real-Home Test Dependencies and Run Full Verification

**Files:**
- Modify: `Tests/MacCleanerTests/Modules/DeveloperCachesExtendedTests.swift`
- Modify: `Tests/MacCleanerTests/Modules/XcodeModuleEnhancedTests.swift`
- Modify: `Tests/MacCleanerTests/Modules/AndroidSDKModuleTests.swift`
- Modify: `Tests/MacCleanerTests/Modules/ModuleSemanticTests.swift`

**Interfaces:**
- Consumes: injectable module homes added in Tasks 5 and 6.
- Produces: deterministic full SwiftPM and Xcode test runs suitable for completion evidence.

- [ ] **Step 1: Replace every default-home scan in named tests with a temporary fixture**

Use `TemporaryDirectory`/`FileManager` setup already present in module tests. Each test creates only the path it asserts, injects `homeDirectory` and any Android environment dictionary, and removes the fixture with `defer`. Preserve semantic assertions; do not weaken them to “scan did not throw”. The exact default-home callers covered are the four files listed above.

- [ ] **Step 2: Verify no named test constructs a real-home standard module**

Run:

```bash
rg -n 'DeveloperCachesModule\(\)|XcodeModule\(\)|AndroidSDKModule\(\)|AIToolCachesModule\(\)|ApplicationCachesModule\(\)' Tests/MacCleanerTests/Modules
```

Expected: no default production-home construction remains in deterministic module suites. Explicit tests of default initialization must not call `scan`.

- [ ] **Step 3: Run all focused safety and snapshot suites**

Run:

```bash
swift test --filter 'CleanupSelectionPolicy|CandidateMerger|DeletionPolicy|TraversalRootPlanner|TraversalSnapshot|ScanContextDirectorySize|ScanCoordinator|DeveloperCaches|ApplicationCaches|XcodeModule|AndroidSDK|IOSSimulators|SystemLogs|DockerModule|AIToolCaches'
```

Expected: zero failures.

- [ ] **Step 4: Run full SwiftPM tests**

Run:

```bash
swift test
```

Expected: process exits 0 with zero failed tests and does not depend on the user's cache contents.

- [ ] **Step 5: Run Release benchmark**

Run:

```bash
swift run -c release MacCleanerBenchmarks
```

Expected: exit 0; search gate passes; snapshot sizes equal legacy sizes; entry reduction is at least 0.50.

- [ ] **Step 6: Regenerate Xcode project only if project inputs changed**

No `project.yml` change is planned. If a new App test source is automatically included by the existing directory source group, do not regenerate. If Xcode does not discover it, run:

```bash
xcodegen generate
```

Then inspect `git diff -- MacCleaner.xcodeproj` before including generated changes.

- [ ] **Step 7: Run full App tests**

Run:

```bash
xcodebuild test -project MacCleaner.xcodeproj -scheme MacCleanerApp -destination 'platform=macOS'
```

Expected: `** TEST SUCCEEDED **` with zero failures.

- [ ] **Step 8: Run a real standard scan as read-only observation**

Build and launch Debug App, run standard scan without selecting or deleting anything, and record total wall time plus traversal metrics. Confirm Homebrew Cellar paths are absent, “发现占用空间” is visible, review badges render, and “全选安全项” excludes review rows. The 72.6-second prior observation is a comparison point, not a pass/fail threshold.

- [ ] **Step 9: Inspect final diff and commit deterministic test cleanup**

Run:

```bash
git diff --check
git status --short
git diff --stat main...HEAD
```

Verify `.workbuddy/` remains untouched and untracked. Commit only test-fixture or generated-project changes from this task:

```bash
git add Tests/MacCleanerTests/Modules/DeveloperCachesExtendedTests.swift Tests/MacCleanerTests/Modules/XcodeModuleEnhancedTests.swift Tests/MacCleanerTests/Modules/AndroidSDKModuleTests.swift Tests/MacCleanerTests/Modules/ModuleSemanticTests.swift
git commit -m "Tests: isolate cleanup scans from user home"
```

---

## Plan Self-Review Checklist

- [x] Every requirement in `docs/superpowers/specs/2026-08-13-safe-shared-scan-design.md` maps to at least one task.
- [x] Every production behavior change begins with focused RED evidence before implementation.
- [x] Eligibility raw values and field names are identical in model, CLI and tests.
- [x] Store and coordinator cancellation interfaces use the same `cancelAll()` and `onTraversalMetrics` names throughout.
- [x] Standard modules use context sizes; specialized large/duplicate scanners are untouched.
- [x] No task introduces persistent state, FSEvents, new dependencies or a machine-specific time gate.
