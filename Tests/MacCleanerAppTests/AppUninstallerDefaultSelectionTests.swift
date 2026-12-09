import Foundation
import MacCleanerCore
import Testing
@testable import DevClean

@MainActor
@Suite("卸载器默认勾选与确认")
struct AppUninstallerDefaultSelectionTests {
    @Test("选中应用后只预勾全选范围内的三种归属")
    func selectingAppChecksSelectAllScopeOnly() async {
        let items = ownershipItems()
        let viewModel = await loadedViewModel(items: items.all)

        #expect(viewModel.selectedResidualPaths == [
            items.exclusive.path, items.heuristic.path, items.unknown.path,
        ])
        #expect(!viewModel.selectedResidualPaths.contains(items.shared.path))
        #expect(!viewModel.selectedResidualPaths.contains(items.unverifiable.path))
    }

    @Test("手动取消的条目在后台扫描完成后仍然未勾选")
    func manualClearSurvivesBackgroundScan() async {
        let app = defaultSelectionApp()
        let items = ownershipItems()
        let cached = AppResidualFiles(groups: [
            ResidualGroup(id: "cached", label: "cached", items: items.all),
        ])
        let fresh = AppResidualFiles(groups: [
            ResidualGroup(id: "fresh", label: "fresh", items: items.all),
        ])
        let cache = InMemorySnapshotCache(initial: makeSnapshot(
            apps: [app],
            residualsByKey: [app.catalogKey: cached]
        ))
        let service = ControlledApplicationScanService()
        let recorder = ScanStateRecorder()
        let viewModel = AppUninstallerViewModel(
            service: service,
            iconProvider: ImmediateTestApplicationIconProvider(),
            snapshotCache: cache
        ) { event in
            await recorder.record(event)
        }

        viewModel.loadApps()
        await recorder.waitUntil { $0.contains(.diskCacheShown) }
        viewModel.selectApp(app)
        viewModel.toggleResidual(items.heuristic)

        await service.waitUntilRequestCount(1)
        await service.finish(
            makeSnapshot(apps: [app], residualsByKey: [app.catalogKey: fresh]),
            request: 1
        )
        await recorder.waitUntil { events in
            events.contains { if case .completed = $0 { true } else { false } }
        }

        #expect(!viewModel.selectedResidualPaths.contains(items.heuristic.path))
        #expect(viewModel.selectedResidualPaths.contains(items.exclusive.path))
        #expect(viewModel.selectedResidualPaths.contains(items.unknown.path))
        #expect(!viewModel.selectedResidualPaths.contains(items.shared.path))
    }

    @Test("确认模型统计名称推测与归属未知的数量")
    func confirmationCountsGuessedOwnership() async {
        let items = ownershipItems()
        let extraHeuristic = defaultItem(
            path: "/tmp/heuristic-extra",
            ownership: .heuristic,
            identity: FileIdentity(device: 1, inode: 9, kind: .regularFile)
        )
        let viewModel = await loadedViewModel(items: items.all + [extraHeuristic])
        viewModel.toggleResidual(items.unknown)

        let summary = viewModel.uninstallSelectionSummary
        #expect(summary.guessedCount == 2)
        #expect(summary.confirmationMessage.contains("其中 2 项按名称推测归属"))
        #expect(summary.footer.hasPrefix("应用 "))
        #expect(summary.footer.contains(" + 关联文件 "))
        #expect(summary.footer.contains(" = 合计 "))
    }

    @Test("没有勾选残留时主按钮是仅卸载应用")
    func primaryButtonDropsResidualsWhenNoneSelected() async {
        let items = ownershipItems()
        let viewModel = await loadedViewModel(items: [items.shared])
        #expect(viewModel.uninstallSelectionSummary.residualCount == 0)
        #expect(viewModel.uninstallSelectionSummary.primaryButtonTitle == "仅卸载应用")
    }

    @Test("仅清理关联文件把残留模式传给服务")
    func residualsOnlyUsesResidualMode() async {
        let app = defaultSelectionApp()
        let item = defaultItem(
            path: "/tmp/exclusive-only",
            ownership: .exclusive,
            identity: FileIdentity(device: 1, inode: 4, kind: .regularFile)
        )
        let service = ModeRecordingUninstallService(app: app, item: item)
        let recorder = ScanStateRecorder()
        let viewModel = AppUninstallerViewModel(service: service) { event in
            await recorder.record(event)
        }
        viewModel.loadApps()
        await recorder.waitUntil { events in
            events.contains { if case .completed = $0 { true } else { false } }
        }
        viewModel.selectApp(app)

        await viewModel.uninstall(mode: .residualsOnly)?.value
        #expect(await service.recordedMode == .residualsOnly)
        #expect(await service.submittedPaths == [item.path])
    }

    @Test("拖入列表外的应用包给出范围提示")
    func unknownDropSetsPrompt() async {
        let viewModel = await loadedViewModel(items: [])
        viewModel.selectAppFromURL(URL(fileURLWithPath: "/tmp/NotInstalled.app"))
        #expect(viewModel.unrecognizedDropMessage?.contains("该应用不在可卸载范围内") == true)
        #expect(viewModel.unrecognizedDropMessage?.contains("/Applications") == true)

        viewModel.selectAppFromURL(URL(fileURLWithPath: "/tmp/notes.txt"))
        #expect(viewModel.unrecognizedDropMessage?.contains("该应用不在可卸载范围内") == true)
    }

    private func loadedViewModel(items: [ResidualItem]) async -> AppUninstallerViewModel {
        let app = defaultSelectionApp()
        let service = ModeRecordingUninstallService(app: app, items: items)
        let recorder = ScanStateRecorder()
        let viewModel = AppUninstallerViewModel(service: service) { event in
            await recorder.record(event)
        }
        viewModel.loadApps()
        await recorder.waitUntil { events in
            events.contains { if case .completed = $0 { true } else { false } }
        }
        viewModel.selectApp(app)
        return viewModel
    }

    private struct OwnershipItems {
        let exclusive: ResidualItem
        let heuristic: ResidualItem
        let unknown: ResidualItem
        let shared: ResidualItem
        let unverifiable: ResidualItem
        var all: [ResidualItem] { [exclusive, heuristic, unknown, shared, unverifiable] }
    }

    private func ownershipItems() -> OwnershipItems {
        let identity = FileIdentity(device: 1, inode: 3, kind: .regularFile)
        return OwnershipItems(
            exclusive: defaultItem(path: "/tmp/exclusive", ownership: .exclusive, identity: identity),
            heuristic: defaultItem(path: "/tmp/heuristic", ownership: .heuristic, identity: identity),
            unknown: defaultItem(path: "/tmp/unknown", ownership: .unknown, identity: identity),
            shared: defaultItem(path: "/tmp/shared", ownership: .shared, identity: identity),
            unverifiable: defaultItem(path: "/tmp/unverifiable", ownership: .exclusive, identity: nil)
        )
    }
}

private func defaultSelectionApp() -> InstalledApp {
    let path = "/Applications/DefaultSelection.app"
    return InstalledApp(
        catalogKey: ApplicationCatalogKey(
            bundleIdentifier: "com.example.default-selection",
            canonicalPath: path
        ),
        name: "DefaultSelection",
        executableName: "DefaultSelection",
        bundleID: "com.example.default-selection",
        version: "1.0",
        path: path,
        bundleSize: 100,
        iconPath: nil,
        vendorToken: "example",
        productToken: "default",
        fileIdentity: nil
    )
}

private func defaultItem(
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
        evidence: []
    )
}

private actor ModeRecordingUninstallService: AppUninstalling {
    let snapshot: ApplicationScanSnapshot
    private(set) var recordedMode: UninstallMode?
    private(set) var submittedPaths: [String] = []

    init(app: InstalledApp, item: ResidualItem) {
        self.init(app: app, items: [item])
    }

    init(app: InstalledApp, items: [ResidualItem]) {
        snapshot = makeSnapshot(
            apps: [app],
            residualsByKey: [
                app.catalogKey: AppResidualFiles(groups: [
                    ResidualGroup(id: "files", label: "files", items: items),
                ]),
            ]
        )
    }

    func refreshApplications() async {}

    func scanApplications(
        onEvent: (@Sendable (ApplicationScanEvent) -> Void)?
    ) async -> ApplicationScanSnapshot {
        snapshot.catalog.applications.forEach { onEvent?(.discovered($0)) }
        let total = snapshot.catalog.applications.count
        onEvent?(.associationProgress(completed: total, total: total))
        return snapshot
    }

    func findResiduals(for app: InstalledApp) async -> AppResidualFiles {
        snapshot.residuals.residuals(for: app.catalogKey)
    }

    func uninstall(
        app: InstalledApp,
        residualItems: [ResidualItem],
        mode: UninstallMode
    ) async -> UninstallReport {
        recordedMode = mode
        submittedPaths = residualItems.map(\.path)
        return UninstallReport(
            appName: app.name,
            appRemoved: false,
            residualsRemoved: residualItems.count,
            failures: 0,
            bytesMovedToTrash: 0
        )
    }
}
