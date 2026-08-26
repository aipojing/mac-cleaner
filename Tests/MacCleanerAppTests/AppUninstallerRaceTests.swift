import Foundation
import MacCleanerCore
import Testing
@testable import DevClean

private func makeApp(_ bundleID: String, suffix: String = "") -> InstalledApp {
    let path = "/Applications/\(bundleID)\(suffix).app"
    return InstalledApp(
        catalogKey: ApplicationCatalogKey(bundleIdentifier: bundleID, canonicalPath: path),
        name: bundleID + suffix,
        executableName: nil,
        bundleID: bundleID,
        version: "1.0",
        path: path,
        bundleSize: 100,
        iconPath: nil,
        vendorToken: "example",
        productToken: suffix.isEmpty ? "app" : suffix,
        fileIdentity: nil
    )
}

private func makeResiduals(label: String, size: Int64 = 10) -> AppResidualFiles {
    let inode = label.utf8.reduce(UInt64(1)) { $0 &* 31 &+ UInt64($1) }
    let identity = FileIdentity(device: 1, inode: inode, kind: .regularFile)
    return AppResidualFiles(groups: [
        ResidualGroup(id: label, label: label, items: [
            ResidualItem(
                path: "/tmp/\(label).plist",
                name: "\(label).plist",
                size: size,
                fileIdentity: identity,
                ownership: .exclusive,
                associatedApplicationKeys: [],
                evidence: []
            ),
        ]),
    ])
}

private func makeSnapshot(apps: [InstalledApp]) -> ApplicationScanSnapshot {
    let catalog = InstalledApplicationCatalog(applications: apps)
    let residuals = ResidualDiscoverySnapshot(
        residualsByApplicationKey: [:],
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
    )
    return ApplicationScanSnapshot(
        catalog: catalog,
        residuals: residuals,
        startedAt: .now,
        completedAt: .now
    )
}

/// 闸门控制的卸载服务 double：findResiduals 挂起直到测试显式放行。
private actor GatedAppUninstalling: AppUninstalling {
    private var gates: [String: CheckedContinuation<AppResidualFiles, Never>] = [:]
    private let residualsByBundleID: [String: AppResidualFiles]
    private let scanDelayNanoseconds: UInt64
    private(set) var scanApplicationsCallCount = 0

    init(
        residualsByBundleID: [String: AppResidualFiles] = [:],
        scanDelayNanoseconds: UInt64 = 0
    ) {
        self.residualsByBundleID = residualsByBundleID
        self.scanDelayNanoseconds = scanDelayNanoseconds
    }

    func scanApplications(
        onEvent: (@Sendable (ApplicationScanEvent) -> Void)?
    ) async -> ApplicationScanSnapshot {
        scanApplicationsCallCount += 1
        if scanDelayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: scanDelayNanoseconds)
        }
        return makeSnapshot(apps: [])
    }

    func findResiduals(for app: InstalledApp) async -> AppResidualFiles {
        await withCheckedContinuation { continuation in
            gates[app.bundleID] = continuation
        }
    }

    func uninstall(app: InstalledApp, residualItems: [ResidualItem]) async -> UninstallReport {
        UninstallReport(
            appName: app.name, appRemoved: false,
            residualsRemoved: 0, failures: 0, bytesMovedToTrash: 0
        )
    }

    func waitForGate(_ bundleID: String) async {
        while gates[bundleID] == nil {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func release(_ bundleID: String) {
        gates.removeValue(forKey: bundleID)?
            .resume(returning: residualsByBundleID[bundleID] ?? AppResidualFiles(groups: []))
    }
}

private struct DelayedAppUninstalling: AppUninstalling {
    let delays: [String: UInt64]
    let residualsByBundleID: [String: AppResidualFiles]

    func scanApplications(
        onEvent: (@Sendable (ApplicationScanEvent) -> Void)?
    ) async -> ApplicationScanSnapshot {
        makeSnapshot(apps: [])
    }

    func findResiduals(for app: InstalledApp) async -> AppResidualFiles {
        if let delay = delays[app.bundleID] {
            try? await Task.sleep(nanoseconds: delay)
        }
        return residualsByBundleID[app.bundleID] ?? AppResidualFiles(groups: [])
    }

    func uninstall(app: InstalledApp, residualItems: [ResidualItem]) async -> UninstallReport {
        UninstallReport(
            appName: app.name, appRemoved: false,
            residualsRemoved: 0, failures: 0, bytesMovedToTrash: 0
        )
    }
}

private actor PrefetchingAppUninstalling: AppUninstalling {
    let apps: [InstalledApp]
    let residualsByCatalogKey: [ApplicationCatalogKey: AppResidualFiles]
    private(set) var residualScanCallCount = 0

    init(apps: [InstalledApp], residualsByCatalogKey: [ApplicationCatalogKey: AppResidualFiles]) {
        self.apps = apps
        self.residualsByCatalogKey = residualsByCatalogKey
    }

    func scanApplications(
        onEvent: (@Sendable (ApplicationScanEvent) -> Void)?
    ) async -> ApplicationScanSnapshot {
        makeSnapshot(apps: apps)
    }

    func findResiduals(for app: InstalledApp) async -> AppResidualFiles {
        residualScanCallCount += 1
        return residualsByCatalogKey[app.catalogKey] ?? AppResidualFiles(groups: [])
    }

    func uninstall(app: InstalledApp, residualItems: [ResidualItem]) async -> UninstallReport {
        UninstallReport(
            appName: app.name, appRemoved: false,
            residualsRemoved: 0, failures: 0, bytesMovedToTrash: 0
        )
    }
}

private actor SlowFirstPrefetchingAppUninstalling: AppUninstalling {
    let apps: [InstalledApp]
    private let slowBundleID: String
    private var slowGate: CheckedContinuation<Void, Never>?

    init(apps: [InstalledApp], slowBundleID: String) {
        self.apps = apps
        self.slowBundleID = slowBundleID
    }

    func scanApplications(
        onEvent: (@Sendable (ApplicationScanEvent) -> Void)?
    ) async -> ApplicationScanSnapshot {
        makeSnapshot(apps: apps)
    }

    func findResiduals(for app: InstalledApp) async -> AppResidualFiles {
        if app.bundleID == slowBundleID {
            await withCheckedContinuation { continuation in
                slowGate = continuation
            }
        }
        return makeResiduals(label: app.bundleID)
    }

    func uninstall(app: InstalledApp, residualItems: [ResidualItem]) async -> UninstallReport {
        UninstallReport(
            appName: app.name, appRemoved: false,
            residualsRemoved: 0, failures: 0, bytesMovedToTrash: 0
        )
    }

    func waitForSlowScan() async {
        while slowGate == nil {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func releaseSlowScan() {
        slowGate?.resume()
        slowGate = nil
    }
}

private actor StatefulUninstalling: AppUninstalling {
    private var currentApps: [InstalledApp]
    private var residualsByCatalogKey: [ApplicationCatalogKey: AppResidualFiles]
    private let reportToReturn: UninstallReport
    private let appsAfterMutation: [InstalledApp]
    private let residualsAfterMutation: [ApplicationCatalogKey: AppResidualFiles]
    private(set) var scanCallCount = 0

    init(
        apps: [InstalledApp],
        residualsByCatalogKey: [ApplicationCatalogKey: AppResidualFiles],
        report: UninstallReport,
        appsAfterMutation: [InstalledApp]? = nil,
        residualsAfterMutation: [ApplicationCatalogKey: AppResidualFiles]? = nil
    ) {
        self.currentApps = apps
        self.residualsByCatalogKey = residualsByCatalogKey
        self.reportToReturn = report
        self.appsAfterMutation = appsAfterMutation ?? apps
        self.residualsAfterMutation = residualsAfterMutation ?? residualsByCatalogKey
    }

    func scanApplications(
        onEvent: (@Sendable (ApplicationScanEvent) -> Void)?
    ) async -> ApplicationScanSnapshot {
        scanCallCount += 1
        return makeSnapshot(apps: currentApps)
    }

    func findResiduals(for app: InstalledApp) async -> AppResidualFiles {
        residualsByCatalogKey[app.catalogKey] ?? AppResidualFiles(groups: [])
    }

    func uninstall(app: InstalledApp, residualItems: [ResidualItem]) async -> UninstallReport {
        if reportToReturn.appRemoved || reportToReturn.residualsRemoved > 0 {
            currentApps = appsAfterMutation
            residualsByCatalogKey = residualsAfterMutation
        }
        return reportToReturn
    }
}

@MainActor
@Suite("App uninstaller residual scan race")
struct AppUninstallerRaceTests {
    @Test("快速切换应用时，后返回的旧扫描结果不得覆盖新选择")
    func staleResidualsDoNotOverrideNewSelection() async {
        let appA = makeApp("com.example.a")
        let appB = makeApp("com.example.b")
        let service = GatedAppUninstalling(residualsByBundleID: [
            appA.bundleID: makeResiduals(label: "A-residual"),
            appB.bundleID: makeResiduals(label: "B-residual"),
        ])
        let viewModel = AppUninstallerViewModel(service: service)

        viewModel.selectApp(appA)
        await service.waitForGate(appA.bundleID)
        viewModel.selectApp(appB)
        await service.waitForGate(appB.bundleID)
        await service.release(appB.bundleID)
        await service.release(appA.bundleID)
        try? await Task.sleep(nanoseconds: 100_000_000)

        #expect(viewModel.selectedApp == appB)
        #expect(viewModel.residuals?.groups.first?.label == "B-residual")
        #expect(viewModel.phase == .ready)
    }

    @Test("直接等待的测试入口下，乱序返回同样被身份校验拦截")
    func staleResidualsDroppedViaIdentityCheck() async {
        let appA = makeApp("com.example.a")
        let appB = makeApp("com.example.b")
        let service = DelayedAppUninstalling(
            delays: [appA.bundleID: 300_000_000],
            residualsByBundleID: [
                appA.bundleID: makeResiduals(label: "A-residual"),
                appB.bundleID: makeResiduals(label: "B-residual"),
            ]
        )
        let viewModel = AppUninstallerViewModel(service: service)

        async let staleScan: Void = viewModel.selectAppForTesting(appA)
        try? await Task.sleep(nanoseconds: 50_000_000)
        await viewModel.selectAppForTesting(appB)
        await staleScan

        #expect(viewModel.selectedApp == appB)
        #expect(viewModel.residuals?.groups.first?.label == "B-residual")
    }

    @Test("loadApps 在扫描在途时重入会被跳过")
    func loadAppsSkipsWhileInFlight() async {
        let service = GatedAppUninstalling(scanDelayNanoseconds: 100_000_000)
        let viewModel = AppUninstallerViewModel(service: service)

        viewModel.loadApps()
        viewModel.loadApps()
        await waitUntil { viewModel.phase == .ready }

        #expect(viewModel.phase == .ready)
        #expect(await service.scanApplicationsCallCount == 1)
    }

    @Test("后台补全总计后打开同一应用复用结果")
    func prefetchesResidualTotalsAndReusesCachedDetails() async {
        let app = makeApp("com.example.prefetch.\(UUID().uuidString)")
        let service = PrefetchingAppUninstalling(
            apps: [app],
            residualsByCatalogKey: [app.catalogKey: makeResiduals(label: "prefetched")]
        )
        let viewModel = AppUninstallerViewModel(service: service)

        viewModel.loadApps()
        await waitUntil { viewModel.hasScannedResidualTotal(for: app) }

        #expect(viewModel.phase == .ready)
        #expect(viewModel.displaySize(for: app) == 110)
        #expect(await service.residualScanCallCount == 1)

        await viewModel.selectAppForTesting(app)
        #expect(viewModel.residuals?.groups.first?.label == "prefetched")
        #expect(await service.residualScanCallCount == 1)
    }

    @Test("单个大应用补全缓慢时，后续应用仍会继续显示总计")
    func slowPrefetchDoesNotBlockLaterApps() async {
        let slowApp = makeApp("com.example.slow.\(UUID().uuidString)")
        let fastApp = makeApp("com.example.fast.\(UUID().uuidString)")
        let service = SlowFirstPrefetchingAppUninstalling(
            apps: [slowApp, fastApp],
            slowBundleID: slowApp.bundleID
        )
        let viewModel = AppUninstallerViewModel(service: service)

        viewModel.loadApps()
        await service.waitForSlowScan()
        await waitUntil { viewModel.hasScannedResidualTotal(for: fastApp) }

        #expect(viewModel.hasScannedResidualTotal(for: fastApp))
        await service.releaseSlowScan()
    }

    @Test("重开卸载器会复用当天的关联文件总计")
    func reusesPersistedResidualTotalAcrossViewModels() async {
        let app = makeApp("com.example.persisted.\(UUID().uuidString)")
        let service = PrefetchingAppUninstalling(
            apps: [app],
            residualsByCatalogKey: [app.catalogKey: makeResiduals(label: "persisted")]
        )

        let firstViewModel = AppUninstallerViewModel(service: service)
        firstViewModel.loadApps()
        await waitUntil { firstViewModel.hasScannedResidualTotal(for: app) }

        let secondViewModel = AppUninstallerViewModel(service: service)
        secondViewModel.loadApps()
        await waitUntil { secondViewModel.hasScannedResidualTotal(for: app) }

        #expect(secondViewModel.displaySize(for: app) == 110)
        #expect(await service.residualScanCallCount == 1)
    }

    @Test("同 bundle ID 多安装按 catalogKey 保持独立关联结果")
    func duplicateBundleIdentifiersUseCatalogKey() async {
        let first = makeApp("com.example.shared", suffix: "-A")
        let second = makeApp("com.example.shared", suffix: "-B")
        let service = PrefetchingAppUninstalling(
            apps: [first, second],
            residualsByCatalogKey: [
                first.catalogKey: makeResiduals(label: "installation-A"),
                second.catalogKey: makeResiduals(label: "installation-B"),
            ]
        )
        let viewModel = AppUninstallerViewModel(service: service)

        await viewModel.selectAppForTesting(first)
        #expect(viewModel.residuals?.groups.first?.label == "installation-A")
        await viewModel.selectAppForTesting(second)
        #expect(viewModel.residuals?.groups.first?.label == "installation-B")
    }

    @Test("卸载完全失败时保留应用、选择和残留详情")
    func failedUninstallKeepsViewModelState() async throws {
        let app = makeApp("com.example.failure.\(UUID().uuidString)")
        let residuals = makeResiduals(label: "failure-residual")
        let service = StatefulUninstalling(
            apps: [app],
            residualsByCatalogKey: [app.catalogKey: residuals],
            report: UninstallReport(
                appName: app.name,
                appRemoved: false,
                residualsRemoved: 0,
                failures: 2,
                bytesMovedToTrash: 0
            )
        )
        let viewModel = AppUninstallerViewModel(service: service)
        viewModel.loadApps()
        await waitUntil { viewModel.hasScannedResidualTotal(for: app) }
        await viewModel.selectAppForTesting(app)
        let item = try #require(viewModel.residuals?.groups.first?.items.first)
        viewModel.toggleResidual(item)

        viewModel.uninstall()
        await waitUntil { viewModel.report != nil }

        #expect(viewModel.apps.contains { $0.catalogKey == app.catalogKey })
        #expect(viewModel.selectedApp?.catalogKey == app.catalogKey)
        #expect(viewModel.residuals?.groups.first?.label == "failure-residual")
        #expect(viewModel.selectedResidualPaths == [item.path])
        #expect(viewModel.phase == .ready)
        #expect(await service.scanCallCount == 1)
    }

    @Test("实际变更后清空全部残留缓存并重新加载 composite")
    func mutationClearsAllResidualCachesAndReloads() async {
        let removed = makeApp("com.example.removed.\(UUID().uuidString)")
        let survivor = makeApp("com.example.survivor.\(UUID().uuidString)")
        let service = StatefulUninstalling(
            apps: [removed, survivor],
            residualsByCatalogKey: [
                removed.catalogKey: makeResiduals(label: "removed-old"),
                survivor.catalogKey: makeResiduals(label: "survivor-old"),
            ],
            report: UninstallReport(
                appName: removed.name,
                appRemoved: true,
                residualsRemoved: 0,
                failures: 0,
                bytesMovedToTrash: removed.bundleSize
            ),
            appsAfterMutation: [survivor],
            residualsAfterMutation: [
                survivor.catalogKey: makeResiduals(label: "survivor-new", size: 50),
            ]
        )
        let viewModel = AppUninstallerViewModel(service: service)
        viewModel.loadApps()
        await waitUntil {
            viewModel.hasScannedResidualTotal(for: removed)
                && viewModel.hasScannedResidualTotal(for: survivor)
        }
        await viewModel.selectAppForTesting(removed)

        viewModel.uninstall()
        await waitUntil {
            viewModel.phase == .ready
                && viewModel.apps.map(\.catalogKey) == [survivor.catalogKey]
                && viewModel.displaySize(for: survivor) == 150
        }

        #expect(await service.scanCallCount == 2)
        #expect(viewModel.selectedApp == nil)
        #expect(viewModel.residuals == nil)
        #expect(viewModel.selectedResidualPaths.isEmpty)
        #expect(!viewModel.hasScannedResidualTotal(for: removed))
        #expect(viewModel.displaySize(for: survivor) == 150)
    }

    @Test("仅残留删除成功也清空全部缓存并重新加载 composite")
    func residualOnlyMutationClearsCachesAndReloads() async {
        let selected = makeApp("com.example.partial.\(UUID().uuidString)")
        let survivor = makeApp("com.example.partial-survivor.\(UUID().uuidString)")
        let service = StatefulUninstalling(
            apps: [selected, survivor],
            residualsByCatalogKey: [
                selected.catalogKey: makeResiduals(label: "partial-old"),
                survivor.catalogKey: makeResiduals(label: "partial-survivor-old"),
            ],
            report: UninstallReport(
                appName: selected.name,
                appRemoved: false,
                residualsRemoved: 1,
                failures: 1,
                bytesMovedToTrash: 10
            ),
            appsAfterMutation: [selected, survivor],
            residualsAfterMutation: [
                selected.catalogKey: AppResidualFiles(groups: []),
                survivor.catalogKey: makeResiduals(label: "partial-survivor-new", size: 50),
            ]
        )
        let viewModel = AppUninstallerViewModel(service: service)
        viewModel.loadApps()
        await waitUntil {
            viewModel.hasScannedResidualTotal(for: selected)
                && viewModel.hasScannedResidualTotal(for: survivor)
        }
        await viewModel.selectAppForTesting(selected)

        viewModel.uninstall()
        await waitUntil {
            viewModel.phase == .ready
                && viewModel.displaySize(for: survivor) == 150
                && viewModel.selectedApp == nil
        }

        #expect(await service.scanCallCount == 2)
        #expect(viewModel.apps.map(\.catalogKey) == [selected.catalogKey, survivor.catalogKey])
        #expect(viewModel.displaySize(for: selected) == 100)
        #expect(viewModel.displaySize(for: survivor) == 150)
    }
}

@MainActor
private func waitUntil(
    attempts: Int = 300,
    condition: @MainActor () -> Bool
) async {
    for _ in 0..<attempts {
        if condition() { return }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
}
