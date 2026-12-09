import AppKit
import Foundation
import MacCleanerCore
import Testing
@testable import DevClean

private actor ImmediateSnapshotService: AppUninstalling {
    let snapshot: ApplicationScanSnapshot
    private(set) var scanCallCount = 0
    private(set) var findResidualsCallCount = 0

    init(apps: [InstalledApp], residualsByKey: [ApplicationCatalogKey: AppResidualFiles]) {
        let catalog = InstalledApplicationCatalog(applications: apps)
        snapshot = ApplicationScanSnapshot(
            catalog: catalog,
            residuals: ResidualDiscoverySnapshot(
                residualsByApplicationKey: residualsByKey,
                rootSignatures: [:],
                catalogGeneration: catalog.generation,
                scannedAt: .now,
                enumerationMetrics: ResidualDiscoveryEnumerationMetrics(
                    rootEnumerationCounts: [:],
                    vendorEnumerationCounts: [:],
                    launchPlistParseCount: 0,
                    candidateAssociationCount: 0,
                    plannedTraversalRootCount: 0
                ),
                candidateFacts: [],
                diagnostics: []
            ),
            startedAt: .now,
            completedAt: .now
        )
    }

    func refreshApplications() async {}

    func scanApplications(
        onEvent: (@Sendable (ApplicationScanEvent) -> Void)?
    ) async -> ApplicationScanSnapshot {
        scanCallCount += 1
        snapshot.catalog.applications.forEach { onEvent?(.discovered($0)) }
        let total = snapshot.catalog.applications.count
        onEvent?(.associationProgress(completed: total, total: total))
        return snapshot
    }

    func findResiduals(for app: InstalledApp) async -> AppResidualFiles {
        findResidualsCallCount += 1
        return snapshot.residuals.residuals(for: app.catalogKey)
    }

    func uninstall(
        app: InstalledApp,
        residualItems: [ResidualItem],
        mode: UninstallMode
    ) async -> UninstallReport {
        UninstallReport(
            appName: app.name,
            appRemoved: false,
            residualsRemoved: 0,
            failures: 1,
            bytesMovedToTrash: 0
        )
    }
}

private actor CompletionGate {
    private var count = 0
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func record(_ event: AppUninstallerScanStateEvent) {
        guard case .completed = event else { return }
        count += 1
        let ready = waiters.filter { count >= $0.0 }
        waiters.removeAll { count >= $0.0 }
        ready.forEach { $0.1.resume() }
    }

    func wait(for expected: Int = 1) async {
        guard count < expected else { return }
        await withCheckedContinuation { waiters.append((expected, $0)) }
    }
}

private final class CountingApplicationIconProvider: ApplicationIconProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    var callCount: Int { lock.withLock { calls } }

    func icon(for app: InstalledApp) async -> NSImage {
        _ = app
        let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            calls += 1
            let ready = waiters.filter { calls >= $0.0 }.map(\.1)
            waiters.removeAll { calls >= $0.0 }
            return ready
        }
        ready.forEach { $0.resume() }
        return NSImage(size: NSSize(width: 32, height: 32))
    }

    func waitUntilCallCount(_ count: Int) async {
        if callCount >= count { return }
        await withCheckedContinuation { continuation in
            lock.withLock {
                if calls >= count {
                    continuation.resume()
                } else {
                    waiters.append((count, continuation))
                }
            }
        }
    }
}

private struct ImmediateSelectionIconProvider: ApplicationIconProviding {
    func icon(for app: InstalledApp) async -> NSImage {
        _ = app
        return NSImage(size: NSSize(width: 32, height: 32))
    }
}

private func selectionApp(name: String = "Demo", bundleID: String = "com.example.demo") -> InstalledApp {
    InstalledApp(
        name: name,
        bundleID: bundleID,
        version: "1.0",
        path: "/Applications/\(name).app",
        bundleSize: 100,
        fileIdentity: nil
    )
}

private func selectionItem(
    path: String,
    ownership: ResidualOwnership,
    identity: FileIdentity?
) -> ResidualItem {
    ResidualItem(
        path: path,
        name: (path as NSString).lastPathComponent,
        size: 10,
        fileIdentity: identity,
        ownership: ownership,
        associatedApplicationKeys: [],
        evidence: [ResidualEvidence(code: "test", detail: "测试依据")]
    )
}

@MainActor
@Suite("App uninstaller selection")
struct AppUninstallerSelectionTests {
    @Test("CleanupSummary 使用 report 成功事实并保留 dry-run 语义")
    func cleanupSummaryUsesReportFactsAndDryRunWording() {
        let report = CleanupReport(
            module: .developerCaches,
            deletedItems: [.previewed(path: "/preview", expectedSize: 100)],
            failedItems: [
                FailedItem(
                    path: "/failed",
                    error: "failed",
                    reason: .unknown,
                    expectedSize: 900
                ),
            ],
            dryRun: true
        )

        let summary = CleanupSummary(reports: [report], dryRun: true)

        #expect(summary.dryRun)
        #expect(summary.expectedSize == 100, "失败目标不得进入 expected")
        #expect(summary.actualFreed == 0)
        #expect(summary.trashedSize == 0)
        #expect(summary.completionTitle == "预览完成")
        #expect(summary.primarySizeLabel == "预计可处理")
        #expect(!summary.hasDiscrepancy)
    }

    @Test("安全隔离与人工恢复失败原因具有明确图标")
    func secureDeletionFailureIconsAreExhaustive() {
        #expect(CleanupFailurePresentation.icon(for: .stagingFailed) == "shippingbox.fill")
        #expect(CleanupFailurePresentation.icon(for: .recoveryRequired) == "lifepreserver.fill")
    }

    @Test("普通失败上限不会截断后置恢复路径与 Finder 动作")
    func ordinaryFailureLimitKeepsLateRecoveryDetailsVisible() {
        var failures = (0..<20).map { index in
            FailedItem(
                path: "/ordinary/\(index)",
                error: "ordinary failure",
                reason: .unknown
            )
        }
        let recoveryPath = "/tmp/late-recovery-bundle"
        failures.append(FailedItem(
            path: "/late-recovery",
            error: "manual recovery required",
            reason: .recoveryRequired,
            recoveryPath: recoveryPath
        ))
        failures.append(FailedItem(
            path: "/ordinary/overflow",
            error: "ordinary overflow",
            reason: .unknown
        ))

        let presentation = CleanupFailureDetailsPresentation(items: failures)
        let recoveryDetail = presentation.visibleDetails.first {
            $0.item.path == "/late-recovery"
        }

        #expect(presentation.visibleDetails.count == 21)
        #expect(presentation.hiddenOrdinaryCount == 1)
        #expect(recoveryDetail?.item.recoveryPath == recoveryPath)
        #expect(recoveryDetail?.finderRevealPath == recoveryPath)
    }

    @Test("卸载完成展示模型区分 app/residual 并保留精确恢复路径")
    func uninstallPresentationKeepsStructuredRecoveryPaths() {
        let appRecovery = "/tmp/app-recovery"
        let residualRecovery = "/tmp/residual-recovery"
        let report = UninstallReport(
            appName: "Demo",
            appRemoved: false,
            residualsRemoved: 0,
            appFailure: FailedItem(
                path: "/Applications/Demo.app",
                error: "app failed",
                reason: .recoveryRequired,
                recoveryPath: appRecovery
            ),
            residualFailures: [
                FailedItem(
                    path: "/tmp/Demo.plist",
                    error: "residual failed",
                    reason: .recoveryRequired,
                    recoveryPath: residualRecovery
                ),
            ],
            bytesMovedToTrash: 0
        )

        let failures = report.failurePresentations

        #expect(failures.count == 2)
        #expect(failures[0].scope == "应用本体")
        #expect(failures[0].recoveryPath == appRecovery)
        #expect(failures[1].scope == "残留项")
        #expect(failures[1].recoveryPath == residualRecovery)
    }

    @Test("快照详情默认勾选全选范围，列表总计直接取 O(1) summary")
    func snapshotDetailsCheckSelectAllScopeAndTotalIsAvailable() async {
        let app = selectionApp()
        let identity = FileIdentity(device: 1, inode: 2, kind: .regularFile)
        let secondIdentity = FileIdentity(device: 1, inode: 3, kind: .regularFile)
        let residuals = AppResidualFiles(groups: [
            ResidualGroup(id: "prefs", label: "Preferences", items: [
                selectionItem(path: "/tmp/a.plist", ownership: .exclusive, identity: identity),
                selectionItem(path: "/tmp/b.plist", ownership: .shared, identity: secondIdentity),
            ]),
        ])
        let service = ImmediateSnapshotService(
            apps: [app],
            residualsByKey: [app.catalogKey: residuals]
        )
        let (viewModel, gate) = makeViewModel(service: service)

        viewModel.loadApps()
        await gate.wait()
        await viewModel.selectAppForTesting(app)

        #expect(viewModel.residuals?.totalItemCount == 2)
        #expect(viewModel.selectedResidualPaths == ["/tmp/a.plist"])
        #expect(viewModel.displaySize(for: app) == 120)
        #expect(viewModel.hasScannedResidualTotal(for: app))
        #expect(await service.findResidualsCallCount == 0)
    }

    @Test("全选只选专属项，逐项可选所有有身份的归属类型")
    func bulkAndIndividualSelectionUseDifferentPolicies() async throws {
        let app = selectionApp()
        let identity = FileIdentity(device: 1, inode: 3, kind: .regularFile)
        let exclusive = selectionItem(path: "/tmp/exclusive", ownership: .exclusive, identity: identity)
        let shared = selectionItem(path: "/tmp/shared", ownership: .shared, identity: identity)
        let heuristic = selectionItem(path: "/tmp/heuristic", ownership: .heuristic, identity: identity)
        let unknown = selectionItem(path: "/tmp/unknown", ownership: .unknown, identity: identity)
        let unverifiable = selectionItem(path: "/tmp/unverifiable", ownership: .exclusive, identity: nil)
        let residuals = AppResidualFiles(groups: [
            ResidualGroup(
                id: "mixed",
                label: "Mixed",
                items: [exclusive, shared, heuristic, unknown, unverifiable]
            ),
        ])
        let service = ImmediateSnapshotService(
            apps: [app],
            residualsByKey: [app.catalogKey: residuals]
        )
        let (viewModel, gate) = makeViewModel(service: service)
        viewModel.loadApps()
        await gate.wait()
        viewModel.selectApp(app)
        // U-6 会预勾全选范围。这个测试仍从空选择验证专属项与逐项策略。
        if viewModel.areAllSelectAllScopeResidualsSelected {
            viewModel.toggleSelectAllScopeResiduals()
        }

        #expect(viewModel.bulkSelectableResidualCount == 1)
        #expect(viewModel.selectedBulkResidualCount == 0)
        #expect(viewModel.bulkSelectionActionTitle == "选择专属项")
        #expect(viewModel.hasBulkSelectableResiduals)
        viewModel.toggleBulkSelectableResiduals()
        #expect(viewModel.selectedResidualPaths == [exclusive.path])
        #expect(viewModel.areAllBulkSelectableResidualsSelected)
        #expect(viewModel.selectedBulkResidualCount == 1)
        #expect(viewModel.bulkSelectionActionTitle == "取消选择专属项")

        for item in [shared, heuristic, unknown] {
            #expect(viewModel.canSelect(item))
            viewModel.toggleResidual(item)
            #expect(viewModel.selectedResidualPaths.contains(item.path))
        }
        #expect(!viewModel.canSelect(unverifiable))
        viewModel.toggleResidual(unverifiable)
        #expect(!viewModel.selectedResidualPaths.contains(unverifiable.path))

        viewModel.toggleBulkSelectableResiduals()
        #expect(!viewModel.selectedResidualPaths.contains(exclusive.path))
        #expect(viewModel.selectedResidualPaths == [shared.path, heuristic.path, unknown.path])
        #expect(viewModel.selectedBulkResidualCount == 0)
        #expect(viewModel.bulkSelectionActionTitle == "选择专属项")
    }

    @Test("全选范围包含有身份的专属/推断/未知条目，排除共用与无身份条目")
    func selectAllScopeExcludesSharedAndUnverifiable() async {
        let items = mixedOwnershipItems()
        let viewModel = await loadedViewModel(items: items.all)

        #expect(viewModel.isInSelectAllScope(items.exclusive))
        #expect(viewModel.isInSelectAllScope(items.heuristic))
        #expect(viewModel.isInSelectAllScope(items.unknown))
        #expect(!viewModel.isInSelectAllScope(items.shared))
        #expect(!viewModel.isInSelectAllScope(items.unverifiable))
        #expect(viewModel.hasSelectAllScopeResiduals)
        #expect(viewModel.selectAllScopeSelectionState == .none)

        viewModel.toggleSelectAllScopeResiduals()

        #expect(viewModel.selectedResidualPaths == [
            items.exclusive.path, items.heuristic.path, items.unknown.path,
        ])
        #expect(viewModel.areAllSelectAllScopeResidualsSelected)
        #expect(viewModel.selectAllScopeSelectionState == .all)
        #expect(viewModel.selectedSelectableResidualCount == 3)
        #expect(viewModel.selectableResidualCount == 4)
    }

    @Test("再次点击取消全选，不影响手动勾选的共用条目")
    func deselectAllKeepsManuallySelectedShared() async {
        let items = mixedOwnershipItems()
        let viewModel = await loadedViewModel(items: items.all)

        viewModel.toggleResidual(items.shared)
        viewModel.toggleResidual(items.heuristic)
        #expect(viewModel.selectAllScopeSelectionState == .partial)

        viewModel.toggleSelectAllScopeResiduals()
        #expect(viewModel.selectedResidualPaths == [
            items.exclusive.path, items.heuristic.path, items.unknown.path, items.shared.path,
        ])
        #expect(viewModel.selectAllScopeSelectionState == .all)

        viewModel.toggleSelectAllScopeResiduals()
        #expect(viewModel.selectedResidualPaths == [items.shared.path])
        #expect(!viewModel.areAllSelectAllScopeResidualsSelected)
        #expect(viewModel.selectAllScopeSelectionState == .none)
    }

    @Test("全选范围为空时不可用且点击无效")
    func selectAllUnavailableWhenScopeEmpty() async {
        let items = mixedOwnershipItems()
        let viewModel = await loadedViewModel(items: [items.shared, items.unverifiable])

        #expect(!viewModel.hasSelectAllScopeResiduals)
        #expect(!viewModel.areAllSelectAllScopeResidualsSelected)
        #expect(viewModel.selectAllScopeSelectionState == .none)

        viewModel.toggleSelectAllScopeResiduals()
        #expect(viewModel.selectedResidualPaths.isEmpty)
    }

    @Test("选择专属项不受全选影响，仍只勾专属条目")
    func bulkSelectionUnchangedBySelectAll() async {
        let items = mixedOwnershipItems()
        let viewModel = await loadedViewModel(items: items.all)

        viewModel.toggleSelectAllScopeResiduals()
        #expect(viewModel.areAllBulkSelectableResidualsSelected)
        #expect(viewModel.bulkSelectionActionTitle == "取消选择专属项")

        viewModel.toggleBulkSelectableResiduals()
        #expect(viewModel.selectedResidualPaths == [items.heuristic.path, items.unknown.path])
        #expect(viewModel.selectAllScopeSelectionState == .partial)

        viewModel.toggleBulkSelectableResiduals()
        #expect(viewModel.selectedResidualPaths == [
            items.exclusive.path, items.heuristic.path, items.unknown.path,
        ])
        #expect(viewModel.selectAllScopeSelectionState == .all)
    }

    @Test("分组三态：未选 / 部分 / 全部，点击部分已选的分组会补齐本组")
    func groupSelectionStateAndToggle() async {
        let fixture = twoGroupFixture()
        let viewModel = await loadedViewModel(groups: fixture.groups)
        let logs = fixture.groups[0]

        #expect(viewModel.selectAllScopeSelectionState(in: logs) == .none)
        #expect(viewModel.hasSelectAllScopeResiduals(in: logs))

        viewModel.toggleResidual(fixture.logsA)
        #expect(viewModel.selectAllScopeSelectionState(in: logs) == .partial)
        #expect(viewModel.selectAllScopeSelectionState == .partial)

        viewModel.toggleSelectAllScopeResiduals(in: logs)
        #expect(viewModel.selectAllScopeSelectionState(in: logs) == .all)
        #expect(viewModel.selectedResidualPaths == [fixture.logsA.path, fixture.logsB.path])

        viewModel.toggleSelectAllScopeResiduals(in: logs)
        #expect(viewModel.selectAllScopeSelectionState(in: logs) == .none)
        #expect(viewModel.selectedResidualPaths.isEmpty)
    }

    @Test("分组切换不影响其他分组，也不动手动勾选的共用条目")
    func groupToggleLeavesOtherGroupsAndSharedUntouched() async {
        let fixture = twoGroupFixture()
        let viewModel = await loadedViewModel(groups: fixture.groups)
        let logs = fixture.groups[0]
        let prefs = fixture.groups[1]

        viewModel.toggleResidual(fixture.logsShared)
        viewModel.toggleResidual(fixture.prefsA)

        viewModel.toggleSelectAllScopeResiduals(in: logs)
        #expect(viewModel.selectedResidualPaths == [
            fixture.logsA.path, fixture.logsB.path, fixture.logsShared.path, fixture.prefsA.path,
        ])
        #expect(viewModel.selectAllScopeSelectionState(in: prefs) == .all)
        #expect(viewModel.selectAllScopeSelectionState == .all)

        viewModel.toggleSelectAllScopeResiduals(in: logs)
        #expect(viewModel.selectedResidualPaths == [fixture.logsShared.path, fixture.prefsA.path])
        #expect(viewModel.selectAllScopeSelectionState == .partial)
    }

    @Test("分组内没有全选范围条目时控件不可用且点击无效")
    func groupWithoutScopeItemsIsUnavailable() async {
        let fixture = twoGroupFixture()
        let viewModel = await loadedViewModel(groups: fixture.groups)
        let sharedOnly = fixture.groups[2]

        #expect(!viewModel.hasSelectAllScopeResiduals(in: sharedOnly))
        #expect(viewModel.selectAllScopeSelectionState(in: sharedOnly) == .none)

        viewModel.toggleResidual(fixture.sharedOnly)
        viewModel.toggleSelectAllScopeResiduals(in: sharedOnly)
        #expect(viewModel.selectedResidualPaths == [fixture.sharedOnly.path])
        #expect(viewModel.selectAllScopeSelectionState(in: sharedOnly) == .none)
    }

    private struct TwoGroupFixture {
        let logsA: ResidualItem
        let logsB: ResidualItem
        let logsShared: ResidualItem
        let prefsA: ResidualItem
        let sharedOnly: ResidualItem

        var groups: [ResidualGroup] {
            [
                ResidualGroup(id: "logs", label: "Logs", items: [logsA, logsB, logsShared]),
                ResidualGroup(id: "prefs", label: "Preferences", items: [prefsA]),
                ResidualGroup(id: "shared", label: "Shared", items: [sharedOnly]),
            ]
        }
    }

    private func twoGroupFixture() -> TwoGroupFixture {
        let identity = FileIdentity(device: 1, inode: 3, kind: .regularFile)
        return TwoGroupFixture(
            logsA: selectionItem(path: "/tmp/logs/a", ownership: .exclusive, identity: identity),
            logsB: selectionItem(path: "/tmp/logs/b", ownership: .unknown, identity: identity),
            logsShared: selectionItem(path: "/tmp/logs/shared", ownership: .shared, identity: identity),
            prefsA: selectionItem(path: "/tmp/prefs/a", ownership: .exclusive, identity: identity),
            sharedOnly: selectionItem(path: "/tmp/shared/only", ownership: .shared, identity: identity)
        )
    }

    private struct MixedOwnershipItems {
        let exclusive: ResidualItem
        let shared: ResidualItem
        let heuristic: ResidualItem
        let unknown: ResidualItem
        let unverifiable: ResidualItem

        var all: [ResidualItem] { [exclusive, shared, heuristic, unknown, unverifiable] }
    }

    private func mixedOwnershipItems() -> MixedOwnershipItems {
        let identity = FileIdentity(device: 1, inode: 3, kind: .regularFile)
        return MixedOwnershipItems(
            exclusive: selectionItem(path: "/tmp/exclusive", ownership: .exclusive, identity: identity),
            shared: selectionItem(path: "/tmp/shared", ownership: .shared, identity: identity),
            heuristic: selectionItem(
                path: "/tmp/JetBrains/IntelliJIdea2026.1",
                ownership: .heuristic,
                identity: identity
            ),
            unknown: selectionItem(path: "/tmp/unknown", ownership: .unknown, identity: identity),
            unverifiable: selectionItem(path: "/tmp/unverifiable", ownership: .exclusive, identity: nil)
        )
    }

    private func loadedViewModel(items: [ResidualItem]) async -> AppUninstallerViewModel {
        await loadedViewModel(groups: [ResidualGroup(id: "mixed", label: "Mixed", items: items)])
    }

    private func loadedViewModel(groups: [ResidualGroup]) async -> AppUninstallerViewModel {
        let app = selectionApp()
        let residuals = AppResidualFiles(groups: groups)
        let service = ImmediateSnapshotService(
            apps: [app],
            residualsByKey: [app.catalogKey: residuals]
        )
        let (viewModel, gate) = makeViewModel(service: service)
        viewModel.loadApps()
        await gate.wait()
        viewModel.selectApp(app)
        // U-6 预勾全选范围。本组测试验证勾选策略，先清掉预勾再开始。
        if viewModel.areAllSelectAllScopeResidualsSelected {
            viewModel.toggleSelectAllScopeResiduals()
        }
        return viewModel
    }

    @Test("搜索只过滤内存 catalog 且不改变当前选择")
    func searchFiltersMemoryWithoutChangingSelection() async {
        let selected = selectionApp(name: "Visual Studio Code", bundleID: "com.microsoft.VSCode")
        let other = selectionApp(name: "Xcode", bundleID: "com.apple.dt.Xcode")
        let service = ImmediateSnapshotService(apps: [selected, other], residualsByKey: [:])
        let (viewModel, gate) = makeViewModel(service: service)
        viewModel.loadApps()
        await gate.wait()
        viewModel.selectApp(selected)

        viewModel.searchText = "  VÍSUAL  "

        #expect(viewModel.filteredApps.map(\.catalogKey) == [selected.catalogKey])
        #expect(viewModel.selectedApp?.catalogKey == selected.catalogKey)
        #expect(viewModel.selectedResidualPaths.isEmpty)
        #expect(await service.scanCallCount == 1)
        #expect(await service.findResidualsCallCount == 0)
    }

    @Test("图标每个 catalogKey 每个会话只加载一次，渲染与切换只读字典")
    func iconLookupUsesSessionMemoryCache() async {
        let first = selectionApp(name: "First", bundleID: "com.example.first")
        let second = selectionApp(name: "Second", bundleID: "com.example.second")
        let service = ImmediateSnapshotService(apps: [first, second], residualsByKey: [:])
        let provider = CountingApplicationIconProvider()
        let gate = CompletionGate()
        let viewModel = AppUninstallerViewModel(
            service: service,
            iconProvider: provider
        ) { event in
            await gate.record(event)
        }

        viewModel.loadApps()
        await gate.wait()
        await provider.waitUntilCallCount(2)
        #expect(provider.callCount == 2)

        for index in 0..<200 {
            let app = index.isMultiple(of: 2) ? first : second
            viewModel.selectApp(app)
            _ = viewModel.cachedIcon(for: app)
            _ = viewModel.cachedIcon(for: app)
        }

        #expect(provider.callCount == 2)
        #expect(await service.scanCallCount == 1)
    }

    private func makeViewModel(
        service: ImmediateSnapshotService
    ) -> (AppUninstallerViewModel, CompletionGate) {
        let gate = CompletionGate()
        let viewModel = AppUninstallerViewModel(
            service: service,
            iconProvider: ImmediateSelectionIconProvider()
        ) { event in
            await gate.record(event)
        }
        return (viewModel, gate)
    }
}
