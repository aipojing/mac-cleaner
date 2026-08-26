import Foundation
import MacCleanerCore
import Testing
@testable import DevClean

private func makeApp(_ bundleID: String, suffix: String = "") -> InstalledApp {
    let path = "/Applications/\(bundleID)\(suffix).app"
    return InstalledApp(
        catalogKey: ApplicationCatalogKey(
            bundleIdentifier: bundleID,
            canonicalPath: path
        ),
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

private func makeResiduals(label: String) -> AppResidualFiles {
    let identity = FileIdentity(device: 1, inode: UInt64(abs(label.hashValue)), kind: .regularFile)
    return AppResidualFiles(groups: [
        ResidualGroup(id: label, label: label, items: [
            ResidualItem(
                path: "/tmp/\(label).plist",
                name: "\(label).plist",
                size: 10,
                fileIdentity: identity,
                ownership: .exclusive,
                associatedApplicationKeys: [],
                evidence: []
            ),
        ]),
    ])
}

private func makeSnapshot(
    apps: [InstalledApp],
    residualsByKey: [ApplicationCatalogKey: AppResidualFiles] = [:]
) -> ApplicationScanSnapshot {
    let catalog = InstalledApplicationCatalog(applications: apps)
    let residuals = ResidualDiscoverySnapshot(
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
    )
    return ApplicationScanSnapshot(
        catalog: catalog,
        residuals: residuals,
        startedAt: .now,
        completedAt: .now
    )
}

private actor GatedCompositeAppUninstalling: AppUninstalling {
    let snapshot: ApplicationScanSnapshot
    private var scanGate: CheckedContinuation<Void, Never>?
    private(set) var scanCallCount = 0

    init(snapshot: ApplicationScanSnapshot) {
        self.snapshot = snapshot
    }

    func scanApplications(
        onEvent: (@Sendable (ApplicationScanEvent) -> Void)?
    ) async -> ApplicationScanSnapshot {
        scanCallCount += 1
        for app in snapshot.catalog.applications {
            onEvent?(.discovered(app))
        }
        onEvent?(.associationProgress(completed: 0, total: snapshot.catalog.applications.count))
        await withCheckedContinuation { continuation in
            scanGate = continuation
        }
        onEvent?(.associationProgress(
            completed: snapshot.catalog.applications.count,
            total: snapshot.catalog.applications.count
        ))
        return snapshot
    }

    func findResiduals(for app: InstalledApp) async -> AppResidualFiles {
        snapshot.residuals.residuals(for: app.catalogKey)
    }

    func uninstall(app: InstalledApp, residualItems: [ResidualItem]) async -> UninstallReport {
        UninstallReport(
            appName: app.name,
            appRemoved: false,
            residualsRemoved: 0,
            failures: 0,
            bytesMovedToTrash: 0
        )
    }

    func waitForScanGate() async {
        while scanGate == nil {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func releaseScan() {
        scanGate?.resume()
        scanGate = nil
    }
}

private actor SnapshotAppUninstalling: AppUninstalling {
    let snapshot: ApplicationScanSnapshot
    private(set) var scanCallCount = 0
    private(set) var findResidualsCallCount = 0

    init(snapshot: ApplicationScanSnapshot) {
        self.snapshot = snapshot
    }

    func scanApplications(
        onEvent: (@Sendable (ApplicationScanEvent) -> Void)?
    ) async -> ApplicationScanSnapshot {
        scanCallCount += 1
        snapshot.catalog.applications.forEach { onEvent?(.discovered($0)) }
        onEvent?(.associationProgress(
            completed: snapshot.catalog.applications.count,
            total: snapshot.catalog.applications.count
        ))
        return snapshot
    }

    func findResiduals(for app: InstalledApp) async -> AppResidualFiles {
        findResidualsCallCount += 1
        return snapshot.residuals.residuals(for: app.catalogKey)
    }

    func uninstall(app: InstalledApp, residualItems: [ResidualItem]) async -> UninstallReport {
        UninstallReport(
            appName: app.name,
            appRemoved: false,
            residualsRemoved: 0,
            failures: 0,
            bytesMovedToTrash: 0
        )
    }
}

private actor GatedResidualAppUninstalling: AppUninstalling {
    private var gates: [ApplicationCatalogKey: CheckedContinuation<AppResidualFiles, Never>] = [:]
    let residualsByKey: [ApplicationCatalogKey: AppResidualFiles]

    init(residualsByKey: [ApplicationCatalogKey: AppResidualFiles]) {
        self.residualsByKey = residualsByKey
    }

    func scanApplications(
        onEvent: (@Sendable (ApplicationScanEvent) -> Void)?
    ) async -> ApplicationScanSnapshot {
        makeSnapshot(apps: [])
    }

    func findResiduals(for app: InstalledApp) async -> AppResidualFiles {
        await withCheckedContinuation { continuation in
            gates[app.catalogKey] = continuation
        }
    }

    func uninstall(app: InstalledApp, residualItems: [ResidualItem]) async -> UninstallReport {
        UninstallReport(
            appName: app.name,
            appRemoved: false,
            residualsRemoved: 0,
            failures: 0,
            bytesMovedToTrash: 0
        )
    }

    func waitForGate(_ key: ApplicationCatalogKey) async {
        while gates[key] == nil {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func release(_ key: ApplicationCatalogKey) {
        gates.removeValue(forKey: key)?.resume(
            returning: residualsByKey[key] ?? AppResidualFiles(groups: [])
        )
    }
}

@MainActor
@Suite("App uninstaller composite scan race")
struct AppUninstallerRaceTests {
    @Test("loadApps 重入只加入同一个 composite scan")
    func loadAppsSkipsWhileInFlight() async {
        let app = makeApp("com.example.one")
        let service = GatedCompositeAppUninstalling(snapshot: makeSnapshot(apps: [app]))
        let viewModel = AppUninstallerViewModel(service: service)

        viewModel.loadApps()
        viewModel.loadApps()
        await service.waitForScanGate()

        #expect(viewModel.apps.map(\.catalogKey) == [app.catalogKey])
        #expect(viewModel.residualPrefetchCompleted == 0)
        #expect(viewModel.residualPrefetchTotal == 1)
        #expect(await service.scanCallCount == 1)

        await service.releaseScan()
        for _ in 0..<100 where viewModel.phase != .ready {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(viewModel.phase == .ready)
    }

    @Test("完整快照一次填充全部总计，切换应用不调用 findResiduals")
    func snapshotPrimesAllResidualDetails() async {
        let first = makeApp("com.example.first")
        let second = makeApp("com.example.second")
        let firstResiduals = makeResiduals(label: "first")
        let secondResiduals = makeResiduals(label: "second")
        let service = SnapshotAppUninstalling(snapshot: makeSnapshot(
            apps: [first, second],
            residualsByKey: [
                first.catalogKey: firstResiduals,
                second.catalogKey: secondResiduals,
            ]
        ))
        let viewModel = AppUninstallerViewModel(service: service)

        viewModel.loadApps()
        for _ in 0..<100 where viewModel.phase != .ready {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(viewModel.displaySize(for: first) == 110)
        #expect(viewModel.displaySize(for: second) == 110)

        await viewModel.selectAppForTesting(first)
        #expect(viewModel.residuals?.groups.first?.label == "first")
        await viewModel.selectAppForTesting(second)
        #expect(viewModel.residuals?.groups.first?.label == "second")
        #expect(await service.findResidualsCallCount == 0)
    }

    @Test("同 bundle ID 多安装按 catalogKey 保持独立关联结果")
    func duplicateBundleIdentifiersUseCatalogKey() async {
        let first = makeApp("com.example.shared", suffix: "-A")
        let second = makeApp("com.example.shared", suffix: "-B")
        let service = SnapshotAppUninstalling(snapshot: makeSnapshot(
            apps: [first, second],
            residualsByKey: [
                first.catalogKey: makeResiduals(label: "installation-A"),
                second.catalogKey: makeResiduals(label: "installation-B"),
            ]
        ))
        let viewModel = AppUninstallerViewModel(service: service)

        viewModel.loadApps()
        for _ in 0..<100 where viewModel.phase != .ready {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        await viewModel.selectAppForTesting(first)
        #expect(viewModel.residuals?.groups.first?.label == "installation-A")
        await viewModel.selectAppForTesting(second)
        #expect(viewModel.residuals?.groups.first?.label == "installation-B")
    }

    @Test("快速切换时旧的兼容查询结果不能覆盖新选择")
    func staleResidualsDoNotOverrideNewSelection() async {
        let first = makeApp("com.example.a")
        let second = makeApp("com.example.b")
        let service = GatedResidualAppUninstalling(residualsByKey: [
            first.catalogKey: makeResiduals(label: "A-residual"),
            second.catalogKey: makeResiduals(label: "B-residual"),
        ])
        let viewModel = AppUninstallerViewModel(service: service)

        viewModel.selectApp(first)
        await service.waitForGate(first.catalogKey)
        viewModel.selectApp(second)
        await service.waitForGate(second.catalogKey)

        await service.release(second.catalogKey)
        await service.release(first.catalogKey)
        try? await Task.sleep(nanoseconds: 100_000_000)

        #expect(viewModel.selectedApp == second)
        #expect(viewModel.residuals?.groups.first?.label == "B-residual")
    }
}
