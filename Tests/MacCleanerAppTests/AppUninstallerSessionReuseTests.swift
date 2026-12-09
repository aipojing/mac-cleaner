import Foundation
import MacCleanerCore
import Testing
@testable import DevClean

/// 扫描按应用目录签名决定复用还是重建。`refreshApplications` 会丢掉这份签名。
private actor SignatureAwareUninstallService: AppUninstalling {
    private let initial: ApplicationScanSnapshot
    private let changed: ApplicationScanSnapshot
    private var signature: Int
    private var cachedSignature: Int?
    private var current: ApplicationScanSnapshot
    private(set) var refreshCount = 0
    private(set) var rebuildCount = 0

    init(
        signature: Int,
        initial: ApplicationScanSnapshot,
        changed: ApplicationScanSnapshot
    ) {
        self.signature = signature
        self.initial = initial
        self.changed = changed
        self.current = initial
    }

    func setSignature(_ value: Int) {
        signature = value
    }

    func refreshApplications() async {
        refreshCount += 1
        cachedSignature = nil
    }

    func scanApplications(
        onEvent: (@Sendable (ApplicationScanEvent) -> Void)?
    ) async -> ApplicationScanSnapshot {
        if cachedSignature == signature {
            current.catalog.applications.forEach { onEvent?(.discovered($0)) }
            return current
        }
        rebuildCount += 1
        cachedSignature = signature
        current = rebuildCount == 1 ? initial : changed
        current.catalog.applications.forEach { onEvent?(.discovered($0)) }
        return current
    }

    func findResiduals(for app: InstalledApp) async -> AppResidualFiles {
        current.residuals.residuals(for: app.catalogKey)
    }

    func uninstall(
        app: InstalledApp,
        residualItems: [ResidualItem],
        mode: UninstallMode
    ) async -> UninstallReport {
        _ = (app, residualItems, mode)
        return UninstallReport(
            appName: app.name,
            appRemoved: false,
            residualsRemoved: 0,
            failures: 1,
            bytesMovedToTrash: 0
        )
    }
}

@MainActor
@Suite("应用卸载器页面复用")
struct AppUninstallerSessionReuseTests {
    private let originalApp = makeApp("com.example.session")
    private let changedApp = makeApp("com.example.session-changed")

    private func makeService() -> SignatureAwareUninstallService {
        SignatureAwareUninstallService(
            signature: 1,
            initial: makeSnapshot(
                apps: [originalApp],
                residualsByKey: [originalApp.catalogKey: makeResiduals(label: "session")]
            ),
            changed: makeSnapshot(
                apps: [changedApp],
                residualsByKey: [changedApp.catalogKey: makeResiduals(label: "changed")]
            )
        )
    }

    private func makeViewModel(
        service: SignatureAwareUninstallService,
        recorder: ScanStateRecorder
    ) -> AppUninstallerViewModel {
        AppUninstallerViewModel(
            service: service,
            iconProvider: ImmediateTestApplicationIconProvider()
        ) { event in
            await recorder.record(event)
        }
    }

    private func waitForCompletion(_ recorder: ScanStateRecorder, count: Int) async {
        await recorder.waitUntil { events in
            events.filter { if case .completed = $0 { true } else { false } }.count >= count
        }
    }

    @Test("进入扫描完成后离开再进入，不刷新存储且页面可卸载")
    func reentryKeepsStoreAndStaysUninstallable() async throws {
        let service = makeService()
        let recorder = ScanStateRecorder()
        let viewModel = makeViewModel(service: service, recorder: recorder)

        viewModel.loadApps()
        await waitForCompletion(recorder, count: 1)
        await viewModel.endSession().value

        viewModel.loadApps()
        await waitForCompletion(recorder, count: 2)

        #expect(await service.refreshCount == 0)
        #expect(await service.rebuildCount == 1)
        #expect(viewModel.phase == .ready)
        #expect(viewModel.apps.map(\.catalogKey) == [originalApp.catalogKey])
        viewModel.selectApp(originalApp)
        let uninstall = try #require(viewModel.uninstall())
        await uninstall.value
    }

    @Test("重新扫描会让存储失效一次")
    func explicitRescanRefreshesOnce() async {
        let service = makeService()
        let recorder = ScanStateRecorder()
        let viewModel = makeViewModel(service: service, recorder: recorder)

        viewModel.loadApps()
        await waitForCompletion(recorder, count: 1)
        viewModel.refreshApps()
        await waitForCompletion(recorder, count: 2)

        #expect(await service.refreshCount == 1)
        #expect(await service.rebuildCount == 2)
        #expect(viewModel.phase == .ready)
    }

    @Test("应用目录签名变化后再进入会重新扫描")
    func signatureChangeOnReentryRebuilds() async {
        let service = makeService()
        let recorder = ScanStateRecorder()
        let viewModel = makeViewModel(service: service, recorder: recorder)

        viewModel.loadApps()
        await waitForCompletion(recorder, count: 1)
        await viewModel.endSession().value
        await service.setSignature(2)

        viewModel.loadApps()
        await waitForCompletion(recorder, count: 2)

        #expect(await service.refreshCount == 0)
        #expect(await service.rebuildCount == 2)
        #expect(viewModel.apps.map(\.catalogKey) == [changedApp.catalogKey])
        #expect(viewModel.phase == .ready)
    }
}
