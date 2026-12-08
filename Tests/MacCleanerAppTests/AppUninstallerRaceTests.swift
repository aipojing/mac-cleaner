import AppKit
import Foundation
import MacCleanerCore
import Testing
@testable import DevClean

private func makeApp(_ bundleID: String, suffix: String = "") -> InstalledApp {
    let path = "/Applications/\(bundleID)\(suffix).app"
    return InstalledApp(
        catalogKey: ApplicationCatalogKey(bundleIdentifier: bundleID, canonicalPath: path),
        name: bundleID + suffix,
        executableName: "\(bundleID)\(suffix)",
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
    return AppResidualFiles(groups: [
        ResidualGroup(id: label, label: label, items: [
            ResidualItem(
                path: "/tmp/\(label).plist",
                name: "\(label).plist",
                size: size,
                fileIdentity: FileIdentity(device: 1, inode: inode, kind: .regularFile),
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

private actor ScanStateRecorder {
    private var events: [AppUninstallerScanStateEvent] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func record(_ event: AppUninstallerScanStateEvent) {
        events.append(event)
        let continuations = waiters
        waiters.removeAll()
        continuations.forEach { $0.resume() }
    }

    func waitUntil(_ predicate: @escaping @Sendable ([AppUninstallerScanStateEvent]) -> Bool) async {
        while !predicate(events) {
            await withCheckedContinuation { waiters.append($0) }
        }
    }
}

private final class GatedAsyncApplicationIconProvider: ApplicationIconProviding, @unchecked Sendable {
    private let lock = NSLock()
    private let images: [NSImage]
    private var calls = 0
    private var active = 0
    private var maximumActive = 0
    private var continuations: [Int: CheckedContinuation<NSImage, Never>] = [:]
    private var releasedCalls: Set<Int> = []
    private var callWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    init(images: [NSImage]) {
        self.images = images
    }

    var callCount: Int { lock.withLock { calls } }
    var maximumActiveCount: Int { lock.withLock { maximumActive } }

    func icon(for app: InstalledApp) async -> NSImage {
        _ = app
        let call = lock.withLock { () -> Int in
            calls += 1
            active += 1
            maximumActive = max(maximumActive, active)
            let ready = callWaiters.filter { calls >= $0.0 }
            callWaiters.removeAll { calls >= $0.0 }
            ready.forEach { $0.1.resume() }
            return calls
        }
        return await withCheckedContinuation { continuation in
            let immediate = lock.withLock { () -> NSImage? in
                if releasedCalls.remove(call) != nil {
                    active -= 1
                    return images[call - 1]
                }
                continuations[call] = continuation
                return nil
            }
            if let immediate { continuation.resume(returning: immediate) }
        }
    }

    func waitUntilCallCount(_ count: Int) async {
        if callCount >= count { return }
        await withCheckedContinuation { continuation in
            lock.withLock {
                if calls >= count {
                    continuation.resume()
                } else {
                    callWaiters.append((count, continuation))
                }
            }
        }
    }

    func release(call: Int) {
        let result = lock.withLock { () -> (CheckedContinuation<NSImage, Never>, NSImage)? in
            if let continuation = continuations.removeValue(forKey: call) {
                active -= 1
                return (continuation, images[call - 1])
            }
            releasedCalls.insert(call)
            return nil
        }
        if let (continuation, image) = result {
            continuation.resume(returning: image)
        }
    }
}

private struct ImmediateTestApplicationIconProvider: ApplicationIconProviding {
    func icon(for app: InstalledApp) async -> NSImage {
        _ = app
        return NSImage(size: NSSize(width: 32, height: 32))
    }
}

private final class InMemorySnapshotCache: ApplicationScanSnapshotCaching, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ApplicationScanSnapshot?
    private var saves: [ApplicationScanSnapshot] = []

    init(initial: ApplicationScanSnapshot?) { stored = initial }

    var savedResidualLabels: [String] {
        lock.withLock {
            saves.flatMap { snapshot in
                snapshot.catalog.applications.flatMap {
                    snapshot.residuals.residuals(for: $0.catalogKey).groups.map(\.id)
                }
            }
        }
    }

    func load() -> ApplicationScanSnapshot? { lock.withLock { stored } }

    func save(_ snapshot: ApplicationScanSnapshot) {
        lock.withLock {
            stored = snapshot
            saves.append(snapshot)
        }
    }

    func clear() { lock.withLock { stored = nil } }

    func waitUntilSaveCount(_ count: Int) async {
        while lock.withLock({ saves.count }) < count {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

private actor ControlledApplicationScanService: AppUninstalling {
    private struct Request {
        let handler: (@Sendable (ApplicationScanEvent) -> Void)?
        let continuation: CheckedContinuation<ApplicationScanSnapshot, Never>
    }

    private var requests: [Int: Request] = [:]
    private var requestWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private(set) var scanCallCount = 0
    private(set) var findResidualsCallCount = 0

    func refreshApplications() async {}

    func scanApplications(
        onEvent: (@Sendable (ApplicationScanEvent) -> Void)?
    ) async -> ApplicationScanSnapshot {
        scanCallCount += 1
        let requestNumber = scanCallCount
        let ready = requestWaiters.filter { requestNumber >= $0.0 }
        requestWaiters.removeAll { requestNumber >= $0.0 }
        ready.forEach { $0.1.resume() }
        return await withCheckedContinuation { continuation in
            requests[requestNumber] = Request(handler: onEvent, continuation: continuation)
        }
    }

    func findResiduals(for app: InstalledApp) async -> AppResidualFiles {
        findResidualsCallCount += 1
        return AppResidualFiles(groups: [])
    }

    func uninstall(app: InstalledApp, residualItems: [ResidualItem]) async -> UninstallReport {
        UninstallReport(
            appName: app.name,
            appRemoved: false,
            residualsRemoved: 0,
            failures: 1,
            bytesMovedToTrash: 0
        )
    }

    func waitUntilRequestCount(_ count: Int) async {
        guard scanCallCount < count else { return }
        await withCheckedContinuation { requestWaiters.append((count, $0)) }
    }

    func emit(_ event: ApplicationScanEvent, request: Int) {
        requests[request]?.handler?(event)
    }

    func finish(_ snapshot: ApplicationScanSnapshot, request: Int) {
        requests.removeValue(forKey: request)?.continuation.resume(returning: snapshot)
    }
}

private actor StatefulApplicationScanService: AppUninstalling {
    private var currentSnapshot: ApplicationScanSnapshot
    private let nextSnapshot: ApplicationScanSnapshot
    private let reportToReturn: UninstallReport
    private(set) var scanCallCount = 0
    private(set) var findResidualsCallCount = 0

    init(
        initial: ApplicationScanSnapshot,
        next: ApplicationScanSnapshot? = nil,
        report: UninstallReport
    ) {
        currentSnapshot = initial
        nextSnapshot = next ?? initial
        reportToReturn = report
    }

    func refreshApplications() async {}

    func scanApplications(
        onEvent: (@Sendable (ApplicationScanEvent) -> Void)?
    ) async -> ApplicationScanSnapshot {
        scanCallCount += 1
        currentSnapshot.catalog.applications.forEach { onEvent?(.discovered($0)) }
        let total = currentSnapshot.catalog.applications.count
        onEvent?(.associationProgress(completed: total, total: total))
        return currentSnapshot
    }

    func findResiduals(for app: InstalledApp) async -> AppResidualFiles {
        findResidualsCallCount += 1
        return currentSnapshot.residuals.residuals(for: app.catalogKey)
    }

    func uninstall(app: InstalledApp, residualItems: [ResidualItem]) async -> UninstallReport {
        if reportToReturn.appRemoved || reportToReturn.residualsRemoved > 0 {
            currentSnapshot = nextSnapshot
        }
        return reportToReturn
    }
}

private actor RefreshOrderingApplicationScanService: AppUninstalling {
    private let initialSnapshot: ApplicationScanSnapshot
    private let refreshedSnapshot: ApplicationScanSnapshot
    private var hasRefreshed = false
    private(set) var refreshCallCount = 0
    private(set) var scanCallCount = 0

    init(initial: ApplicationScanSnapshot, refreshed: ApplicationScanSnapshot) {
        initialSnapshot = initial
        refreshedSnapshot = refreshed
    }

    func refreshApplications() async {
        refreshCallCount += 1
        hasRefreshed = true
    }

    func scanApplications(
        onEvent: (@Sendable (ApplicationScanEvent) -> Void)?
    ) async -> ApplicationScanSnapshot {
        scanCallCount += 1
        let snapshot = hasRefreshed ? refreshedSnapshot : initialSnapshot
        snapshot.catalog.applications.forEach { onEvent?(.discovered($0)) }
        return snapshot
    }

    func findResiduals(for app: InstalledApp) async -> AppResidualFiles {
        AppResidualFiles(groups: [])
    }

    func uninstall(app: InstalledApp, residualItems: [ResidualItem]) async -> UninstallReport {
        UninstallReport(
            appName: app.name,
            appRemoved: false,
            residualsRemoved: 0,
            failures: 1,
            bytesMovedToTrash: 0
        )
    }
}

private actor GatedUninstallApplicationScanService: AppUninstalling {
    private let initialSnapshot: ApplicationScanSnapshot
    private let refreshedSnapshot: ApplicationScanSnapshot
    private let uninstallReport: UninstallReport
    private var hasRefreshed = false
    private var uninstallContinuation: CheckedContinuation<Void, Never>?
    private var uninstallWaiters: [CheckedContinuation<Void, Never>] = []
    private var unexpectedScanContinuation: CheckedContinuation<ApplicationScanSnapshot, Never>?
    private(set) var scanCallCount = 0
    private(set) var refreshCallCount = 0

    init(
        initial: ApplicationScanSnapshot,
        refreshed: ApplicationScanSnapshot? = nil,
        report: UninstallReport
    ) {
        initialSnapshot = initial
        refreshedSnapshot = refreshed ?? initial
        uninstallReport = report
    }

    func refreshApplications() async {
        refreshCallCount += 1
        hasRefreshed = true
    }

    func scanApplications(
        onEvent: (@Sendable (ApplicationScanEvent) -> Void)?
    ) async -> ApplicationScanSnapshot {
        scanCallCount += 1
        if scanCallCount >= 3 {
            return await withCheckedContinuation {
                unexpectedScanContinuation = $0
            }
        }
        let snapshot = hasRefreshed ? refreshedSnapshot : initialSnapshot
        snapshot.catalog.applications.forEach { onEvent?(.discovered($0)) }
        return snapshot
    }

    func findResiduals(for app: InstalledApp) async -> AppResidualFiles {
        AppResidualFiles(groups: [])
    }

    func uninstall(app: InstalledApp, residualItems: [ResidualItem]) async -> UninstallReport {
        let waiters = uninstallWaiters
        uninstallWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { uninstallContinuation = $0 }
        return uninstallReport
    }

    func waitUntilUninstallStarted() async {
        guard uninstallContinuation == nil else { return }
        await withCheckedContinuation { uninstallWaiters.append($0) }
    }

    func releaseUninstall() {
        uninstallContinuation?.resume()
        uninstallContinuation = nil
    }

    func releaseUnexpectedScan() {
        unexpectedScanContinuation?.resume(returning: refreshedSnapshot)
        unexpectedScanContinuation = nil
    }
}

private actor PageSessionLifecycleApplicationScanService: AppUninstalling {
    private let initialSnapshot: ApplicationScanSnapshot
    private let refreshedSnapshot: ApplicationScanSnapshot
    private var refreshContinuation: CheckedContinuation<Void, Never>?
    private var refreshWaiters: [CheckedContinuation<Void, Never>] = []
    private var isRefreshed = false
    private(set) var scanCallCount = 0
    private(set) var refreshCallCount = 0

    init(initial: ApplicationScanSnapshot, refreshed: ApplicationScanSnapshot) {
        initialSnapshot = initial
        refreshedSnapshot = refreshed
    }

    func refreshApplications() async {
        refreshCallCount += 1
        let waiters = refreshWaiters
        refreshWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { refreshContinuation = $0 }
        isRefreshed = true
    }

    func scanApplications(
        onEvent: (@Sendable (ApplicationScanEvent) -> Void)?
    ) async -> ApplicationScanSnapshot {
        scanCallCount += 1
        let snapshot = isRefreshed ? refreshedSnapshot : initialSnapshot
        snapshot.catalog.applications.forEach { onEvent?(.discovered($0)) }
        return snapshot
    }

    func findResiduals(for app: InstalledApp) async -> AppResidualFiles {
        AppResidualFiles(groups: [])
    }

    func uninstall(app: InstalledApp, residualItems: [ResidualItem]) async -> UninstallReport {
        UninstallReport(
            appName: app.name,
            appRemoved: false,
            residualsRemoved: 0,
            failures: 1,
            bytesMovedToTrash: 0
        )
    }

    func waitUntilRefreshStarted() async {
        guard refreshContinuation == nil else { return }
        await withCheckedContinuation { refreshWaiters.append($0) }
    }

    func releaseRefresh() {
        refreshContinuation?.resume()
        refreshContinuation = nil
    }
}

@MainActor
@Suite("App uninstaller snapshot race")
struct AppUninstallerRaceTests {
    @Test("discovered 立即显示，完整快照随后补齐当前应用关联详情")
    func discoveredAppearsBeforeSnapshotAndSelectionFillsAtCompletion() async {
        let app = makeApp("com.example.early")
        let residuals = makeResiduals(label: "early-residual")
        let service = ControlledApplicationScanService()
        let recorder = ScanStateRecorder()
        let viewModel = makeViewModel(service: service, recorder: recorder)

        viewModel.loadApps()
        await service.waitUntilRequestCount(1)
        await service.emit(.discovered(app), request: 1)
        await recorder.waitUntil { $0.contains(.discovered(app.catalogKey)) }

        #expect(viewModel.apps.map(\.catalogKey) == [app.catalogKey])
        viewModel.selectApp(app)
        #expect(viewModel.selectedApp?.catalogKey == app.catalogKey)
        #expect(viewModel.residuals == nil)
        #expect(viewModel.phase == .loadingApps)

        await service.emit(.associationProgress(completed: 0, total: 1), request: 1)
        await recorder.waitUntil { $0.contains(.associationProgress(completed: 0, total: 1)) }
        #expect(viewModel.associationProgressText == "正在统计 1 个应用的关联资源，约需一分钟")

        await service.finish(
            makeSnapshot(apps: [app], residualsByKey: [app.catalogKey: residuals]),
            request: 1
        )
        await waitForCompletion(recorder)

        #expect(viewModel.phase == .ready)
        #expect(viewModel.selectedApp?.catalogKey == app.catalogKey)
        #expect(viewModel.residuals?.groups.first?.label == "early-residual")
        #expect(viewModel.selectedResidualPaths.isEmpty)
    }

    @Test("discovered 不等待异步图标，旧会话图标被拒且切换渲染不触发新 I/O")
    func iconPipelineDoesNotBlockDiscoveryAndRejectsStaleCompletion() async {
        let app = makeApp("com.example.icon")
        let oldImage = NSImage(size: NSSize(width: 21, height: 21))
        let freshImage = NSImage(size: NSSize(width: 22, height: 22))
        let provider = GatedAsyncApplicationIconProvider(images: [oldImage, freshImage])
        let service = ControlledApplicationScanService()
        let recorder = ScanStateRecorder()
        let viewModel = AppUninstallerViewModel(
            service: service,
            iconProvider: provider
        ) { event in
            await recorder.record(event)
        }

        viewModel.loadApps()
        await service.waitUntilRequestCount(1)
        await service.emit(.discovered(app), request: 1)
        await recorder.waitUntil { $0.contains(.discovered(app.catalogKey)) }
        await provider.waitUntilCallCount(1)

        #expect(viewModel.apps.map(\.catalogKey) == [app.catalogKey])
        #expect(viewModel.phase == .loadingApps)
        #expect(viewModel.cachedIcon(for: app) !== oldImage)

        viewModel.endSession()
        viewModel.loadApps()
        await service.waitUntilRequestCount(2)
        await service.emit(.discovered(app), request: 2)
        await recorder.waitUntil { events in
            events.filter { $0 == .discovered(app.catalogKey) }.count == 2
        }
        await provider.waitUntilCallCount(2)

        provider.release(call: 1)
        await recorder.waitUntil { $0.contains(.staleIconCompletionRejected(app.catalogKey)) }
        #expect(viewModel.cachedIcon(for: app) !== oldImage)

        provider.release(call: 2)
        await recorder.waitUntil { $0.contains(.iconLoaded(app.catalogKey)) }
        #expect(viewModel.cachedIcon(for: app) === freshImage)

        for _ in 0..<200 {
            viewModel.selectApp(app)
            _ = viewModel.cachedIcon(for: app)
            _ = viewModel.cachedIcon(for: app)
        }
        #expect(provider.callCount == 2)

        await service.finish(makeSnapshot(apps: [app]), request: 2)
        await service.finish(makeSnapshot(apps: [app]), request: 1)
    }

    @Test("异步图标 pipeline 并发上限为四且不阻塞 discovered")
    func iconPipelineIsBounded() async {
        let apps = (0..<8).map { makeApp("com.example.icon-\($0)") }
        let images = apps.indices.map { index in
            NSImage(size: NSSize(width: 30 + index, height: 30 + index))
        }
        let provider = GatedAsyncApplicationIconProvider(images: images)
        let service = ControlledApplicationScanService()
        let recorder = ScanStateRecorder()
        let viewModel = AppUninstallerViewModel(
            service: service,
            iconProvider: provider
        ) { event in
            await recorder.record(event)
        }

        viewModel.loadApps()
        await service.waitUntilRequestCount(1)
        for app in apps {
            await service.emit(.discovered(app), request: 1)
        }
        await recorder.waitUntil { events in
            events.filter { if case .discovered = $0 { true } else { false } }.count == apps.count
        }
        await provider.waitUntilCallCount(4)

        #expect(viewModel.apps.count == apps.count)
        #expect(provider.callCount == 4)
        #expect(provider.maximumActiveCount == 4)

        for call in 1...4 { provider.release(call: call) }
        await provider.waitUntilCallCount(8)
        #expect(provider.maximumActiveCount == 4)
        for call in 5...8 { provider.release(call: call) }
        await recorder.waitUntil { events in
            events.filter { if case .iconLoaded = $0 { true } else { false } }.count == apps.count
        }

        await service.finish(makeSnapshot(apps: apps), request: 1)
    }

    @Test("在途 load 重入只发起一次 composite scan")
    func loadAppsCoalescesReentry() async {
        let service = ControlledApplicationScanService()
        let recorder = ScanStateRecorder()
        let viewModel = makeViewModel(service: service, recorder: recorder)

        viewModel.loadApps()
        viewModel.loadApps()
        await service.waitUntilRequestCount(1)
        await service.finish(makeSnapshot(apps: []), request: 1)
        await waitForCompletion(recorder)

        #expect(await service.scanCallCount == 1)
    }

    @Test("完整扫描后切换 200 次只查内存快照")
    func twoHundredSwitchesDoNotCallService() async {
        let apps = (0..<200).map { makeApp("com.example.app\($0)") }
        let residuals = Dictionary(uniqueKeysWithValues: apps.enumerated().map { index, app in
            (app.catalogKey, makeResiduals(label: "residual-\(index)"))
        })
        let service = ControlledApplicationScanService()
        let recorder = ScanStateRecorder()
        let viewModel = makeViewModel(service: service, recorder: recorder)

        viewModel.loadApps()
        await service.waitUntilRequestCount(1)
        await service.finish(makeSnapshot(apps: apps, residualsByKey: residuals), request: 1)
        await waitForCompletion(recorder)

        for index in 0..<200 {
            viewModel.selectApp(apps[index])
            #expect(viewModel.phase == .ready)
            #expect(viewModel.residuals?.groups.first?.label == "residual-\(index)")
            #expect(viewModel.selectedResidualPaths.isEmpty)
        }

        #expect(await service.scanCallCount == 1)
        #expect(await service.findResidualsCallCount == 0)
    }

    @Test("refresh 后旧 generation 的事件与最终快照都不能回写")
    func refreshRejectsOldEventsAndSnapshot() async {
        let oldApp = makeApp("com.example.old")
        let staleApp = makeApp("com.example.stale")
        let newApp = makeApp("com.example.new")
        let service = ControlledApplicationScanService()
        let recorder = ScanStateRecorder()
        let viewModel = makeViewModel(service: service, recorder: recorder)

        viewModel.loadApps()
        await service.waitUntilRequestCount(1)
        await service.emit(.discovered(oldApp), request: 1)
        await recorder.waitUntil { $0.contains(.discovered(oldApp.catalogKey)) }

        viewModel.refreshApps()
        await service.waitUntilRequestCount(2)
        await service.emit(.discovered(newApp), request: 2)
        await recorder.waitUntil { $0.contains(.discovered(newApp.catalogKey)) }
        await service.finish(makeSnapshot(apps: [newApp]), request: 2)
        await waitForCompletion(recorder)

        await service.emit(.discovered(staleApp), request: 1)
        #expect(viewModel.apps.map(\.catalogKey) == [newApp.catalogKey])
        await service.finish(makeSnapshot(apps: [oldApp, staleApp]), request: 1)
        await recorder.waitUntil { events in
            events.contains { if case .staleCompletionRejected = $0 { true } else { false } }
        }

        #expect(viewModel.apps.map(\.catalogKey) == [newApp.catalogKey])
        #expect(viewModel.phase == .ready)
        #expect(await service.scanCallCount == 2)
    }

    @Test("refresh 先等待 service stores 无效化再开始新扫描")
    func refreshInvalidatesServiceBeforeScanning() async {
        let oldApp = makeApp("com.example.refresh-old")
        let newApp = makeApp("com.example.refresh-new")
        let service = RefreshOrderingApplicationScanService(
            initial: makeSnapshot(apps: [oldApp]),
            refreshed: makeSnapshot(apps: [newApp])
        )
        let recorder = ScanStateRecorder()
        let viewModel = makeViewModel(service: service, recorder: recorder)

        viewModel.loadApps()
        await waitForCompletion(recorder, count: 1)
        viewModel.refreshApps()
        await waitForCompletion(recorder, count: 2)

        #expect(await service.refreshCallCount == 1)
        #expect(await service.scanCallCount == 2)
        #expect(viewModel.apps.map(\.catalogKey) == [newApp.catalogKey])
    }

    @Test("refresh 使在途卸载结果失效且不会清空新会话或触发额外扫描")
    func refreshRejectsStaleUninstallResult() async throws {
        let oldApp = makeApp("com.example.uninstall-old")
        let newApp = makeApp("com.example.uninstall-new")
        let service = GatedUninstallApplicationScanService(
            initial: makeSnapshot(apps: [oldApp]),
            refreshed: makeSnapshot(apps: [newApp]),
            report: UninstallReport(
                appName: oldApp.name,
                appRemoved: true,
                residualsRemoved: 0,
                failures: 0,
                bytesMovedToTrash: oldApp.bundleSize
            )
        )
        let recorder = ScanStateRecorder()
        let viewModel = makeViewModel(service: service, recorder: recorder)
        viewModel.loadApps()
        await waitForCompletion(recorder, count: 1)
        viewModel.selectApp(oldApp)

        let uninstallTask = try #require(viewModel.uninstall())
        await service.waitUntilUninstallStarted()
        viewModel.refreshApps()
        await waitForCompletion(recorder, count: 2)
        await service.releaseUninstall()
        await uninstallTask.value

        #expect(await service.scanCallCount == 2)
        #expect(viewModel.applicationSnapshot?.catalog.byKey[newApp.catalogKey] != nil)
        #expect(viewModel.apps.map(\.catalogKey) == [newApp.catalogKey])
        #expect(viewModel.phase == .ready)
        #expect(viewModel.report == nil)
        await service.releaseUnexpectedScan()
    }

    @Test("卸载进行中禁止切换、拖放和修改残留选择")
    func uninstallingDisablesSelectionInteractions() async throws {
        let first = makeApp("com.example.interaction-first")
        let second = makeApp("com.example.interaction-second")
        let firstResiduals = makeResiduals(label: "interaction")
        let service = GatedUninstallApplicationScanService(
            initial: makeSnapshot(
                apps: [first, second],
                residualsByKey: [first.catalogKey: firstResiduals]
            ),
            report: failedReport(for: first)
        )
        let recorder = ScanStateRecorder()
        let viewModel = makeViewModel(service: service, recorder: recorder)
        viewModel.loadApps()
        await waitForCompletion(recorder)
        viewModel.selectApp(first)
        let item = try #require(viewModel.residuals?.groups.first?.items.first)
        viewModel.toggleResidual(item)

        let uninstallTask = try #require(viewModel.uninstall())
        await service.waitUntilUninstallStarted()
        #expect(viewModel.phase == .uninstalling)
        viewModel.toggleResidual(item)
        viewModel.toggleBulkSelectableResiduals()
        viewModel.toggleSelectAllScopeResiduals()
        viewModel.selectApp(second)
        viewModel.selectAppFromURL(URL(fileURLWithPath: second.path))

        #expect(viewModel.selectedApp?.catalogKey == first.catalogKey)
        #expect(viewModel.selectedResidualPaths == [item.path])
        #expect(viewModel.uninstall() == nil)

        await service.releaseUninstall()
        await uninstallTask.value
        #expect(viewModel.phase == .ready)
    }

    @Test("离开页面立即释放快照，快速重入等待 service 无效化后重建会话")
    func endingPageSessionReleasesSnapshotAndReentryWaitsForInvalidation() async {
        let oldApp = makeApp("com.example.lifecycle-old")
        let freshApp = makeApp("com.example.lifecycle-fresh")
        let service = PageSessionLifecycleApplicationScanService(
            initial: makeSnapshot(apps: [oldApp]),
            refreshed: makeSnapshot(apps: [freshApp])
        )
        let recorder = ScanStateRecorder()
        let viewModel = makeViewModel(service: service, recorder: recorder)
        viewModel.loadApps()
        await waitForCompletion(recorder, count: 1)
        viewModel.selectApp(oldApp)

        viewModel.endSession()
        #expect(viewModel.applicationSnapshot == nil)
        #expect(viewModel.apps.isEmpty)
        #expect(viewModel.selectedApp == nil)
        #expect(viewModel.residuals == nil)
        #expect(viewModel.selectedResidualPaths.isEmpty)
        await service.waitUntilRefreshStarted()

        viewModel.loadApps()
        #expect(await service.scanCallCount == 1)
        #expect(viewModel.phase == .loadingApps)
        await service.releaseRefresh()
        await waitForCompletion(recorder, count: 2)

        #expect(await service.refreshCallCount == 1)
        #expect(await service.scanCallCount == 2)
        #expect(viewModel.apps.map(\.catalogKey) == [freshApp.catalogKey])
        #expect(viewModel.applicationSnapshot?.catalog.byKey[freshApp.catalogKey] != nil)
        #expect(viewModel.phase == .ready)
    }

    @Test("同 bundle ID 多安装按 catalogKey 保持独立关联结果")
    func duplicateBundleIdentifiersUseCatalogKey() async {
        let first = makeApp("com.example.shared", suffix: "-A")
        let second = makeApp("com.example.shared", suffix: "-B")
        let snapshot = makeSnapshot(
            apps: [first, second],
            residualsByKey: [
                first.catalogKey: makeResiduals(label: "installation-A"),
                second.catalogKey: makeResiduals(label: "installation-B"),
            ]
        )
        let service = StatefulApplicationScanService(
            initial: snapshot,
            report: failedReport(for: first)
        )
        let recorder = ScanStateRecorder()
        let viewModel = makeViewModel(service: service, recorder: recorder)

        viewModel.loadApps()
        await waitForCompletion(recorder)
        await viewModel.selectAppForTesting(first)
        #expect(viewModel.residuals?.groups.first?.label == "installation-A")
        await viewModel.selectAppForTesting(second)
        #expect(viewModel.residuals?.groups.first?.label == "installation-B")
        #expect(await service.findResidualsCallCount == 0)
    }

    @Test("完全失败保留快照、选择、详情和勾选")
    func failedUninstallPreservesState() async throws {
        let app = makeApp("com.example.failure")
        let residuals = makeResiduals(label: "failure-residual")
        let service = StatefulApplicationScanService(
            initial: makeSnapshot(apps: [app], residualsByKey: [app.catalogKey: residuals]),
            report: failedReport(for: app)
        )
        let recorder = ScanStateRecorder()
        let viewModel = makeViewModel(service: service, recorder: recorder)
        viewModel.loadApps()
        await waitForCompletion(recorder)
        viewModel.selectApp(app)
        let item = try #require(viewModel.residuals?.groups.first?.items.first)
        viewModel.toggleResidual(item)

        let task = try #require(viewModel.uninstall())
        await task.value

        #expect(viewModel.apps.map(\.catalogKey) == [app.catalogKey])
        #expect(viewModel.selectedApp?.catalogKey == app.catalogKey)
        #expect(viewModel.residuals?.groups.first?.label == "failure-residual")
        #expect(viewModel.selectedResidualPaths == [item.path])
        #expect(viewModel.phase == .ready)
        #expect(await service.scanCallCount == 1)
    }

    @Test("应用删除或仅残留删除后只重新扫描一次，完成后以新结果替换派生缓存", arguments: [true, false])
    func successfulMutationStartsOneFreshCompositeScan(appRemoved: Bool) async throws {
        let removed = makeApp("com.example.removed")
        let survivor = makeApp("com.example.survivor")
        let initial = makeSnapshot(
            apps: [removed, survivor],
            residualsByKey: [
                removed.catalogKey: makeResiduals(label: "removed-old"),
                survivor.catalogKey: makeResiduals(label: "survivor-old"),
            ]
        )
        let refreshed = makeSnapshot(
            apps: [survivor],
            residualsByKey: [survivor.catalogKey: makeResiduals(label: "survivor-new", size: 50)]
        )
        let service = StatefulApplicationScanService(
            initial: initial,
            next: refreshed,
            report: UninstallReport(
                appName: removed.name,
                appRemoved: appRemoved,
                residualsRemoved: appRemoved ? 0 : 1,
                failures: 0,
                bytesMovedToTrash: removed.bundleSize
            )
        )
        let recorder = ScanStateRecorder()
        let viewModel = makeViewModel(service: service, recorder: recorder)
        viewModel.loadApps()
        await waitForCompletion(recorder, count: 1)
        viewModel.selectApp(removed)

        let task = try #require(viewModel.uninstall())
        await task.value
        await waitForCompletion(recorder, count: 2)

        #expect(await service.scanCallCount == 2)
        #expect(viewModel.apps.map(\.catalogKey) == [survivor.catalogKey])
        #expect(viewModel.selectedApp == nil)
        #expect(viewModel.residuals == nil)
        #expect(viewModel.selectedResidualPaths.isEmpty)
        #expect(viewModel.displaySize(for: survivor) == 150)
    }

    @Test("再次进入页面时先显示上次结果，后台扫描完成后替换，期间不能卸载")
    func reentryShowsCachedResultsWhileRescanning() async {
        let app = makeApp("com.example.cached")
        let residuals = makeResiduals(label: "cached-residual")
        let service = ControlledApplicationScanService()
        let recorder = ScanStateRecorder()
        let viewModel = makeViewModel(service: service, recorder: recorder)

        viewModel.loadApps()
        await service.waitUntilRequestCount(1)
        #expect(!viewModel.isShowingCachedResults)
        await service.finish(
            makeSnapshot(apps: [app], residualsByKey: [app.catalogKey: residuals]),
            request: 1
        )
        await waitForCompletion(recorder)

        await viewModel.endSession().value
        #expect(viewModel.apps.isEmpty)

        viewModel.loadApps()
        await service.waitUntilRequestCount(2)
        #expect(viewModel.apps.map(\.catalogKey) == [app.catalogKey])
        #expect(viewModel.isShowingCachedResults)
        #expect(viewModel.associationProgressText == "显示的是上次扫描结果，正在后台更新")
        viewModel.selectApp(app)
        #expect(viewModel.residuals?.groups.first?.id == "cached-residual")
        #expect(viewModel.uninstall() == nil)

        let fresh = makeResiduals(label: "fresh-residual")
        await service.finish(
            makeSnapshot(apps: [app], residualsByKey: [app.catalogKey: fresh]),
            request: 2
        )
        await waitForCompletion(recorder, count: 2)
        #expect(!viewModel.isShowingCachedResults)
        #expect(viewModel.residuals?.groups.first?.id == "fresh-residual")
        #expect(viewModel.phase == .ready)
    }

    @Test("启动后第一次进入：先显示磁盘上的上次结果，扫描完成后写回磁盘")
    func firstEntryShowsDiskCacheAndSavesFreshResult() async {
        let app = makeApp("com.example.disk")
        let cache = InMemorySnapshotCache(
            initial: makeSnapshot(
                apps: [app],
                residualsByKey: [app.catalogKey: makeResiduals(label: "disk-residual")]
            )
        )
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
        #expect(viewModel.apps.map(\.catalogKey) == [app.catalogKey])
        #expect(viewModel.isShowingCachedResults)
        viewModel.selectApp(app)
        #expect(viewModel.residuals?.groups.first?.id == "disk-residual")
        #expect(viewModel.uninstall() == nil)

        await service.waitUntilRequestCount(1)
        await service.finish(
            makeSnapshot(
                apps: [app],
                residualsByKey: [app.catalogKey: makeResiduals(label: "fresh-residual")]
            ),
            request: 1
        )
        await waitForCompletion(recorder)
        #expect(!viewModel.isShowingCachedResults)
        #expect(viewModel.residuals?.groups.first?.id == "fresh-residual")
        await cache.waitUntilSaveCount(1)
        #expect(cache.savedResidualLabels == ["fresh-residual"])
    }

    private func makeViewModel(
        service: any AppUninstalling,
        recorder: ScanStateRecorder
    ) -> AppUninstallerViewModel {
        AppUninstallerViewModel(
            service: service,
            iconProvider: ImmediateTestApplicationIconProvider()
        ) { event in
            await recorder.record(event)
        }
    }

    private func waitForCompletion(_ recorder: ScanStateRecorder, count: Int = 1) async {
        await recorder.waitUntil { events in
            events.filter { if case .completed = $0 { true } else { false } }.count >= count
        }
    }

    private func failedReport(for app: InstalledApp) -> UninstallReport {
        UninstallReport(
            appName: app.name,
            appRemoved: false,
            residualsRemoved: 0,
            failures: 1,
            bytesMovedToTrash: 0
        )
    }
}
