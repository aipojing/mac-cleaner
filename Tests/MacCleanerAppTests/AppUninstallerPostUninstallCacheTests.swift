import AppKit
import Foundation
import MacCleanerCore
import Testing
@testable import DevClean

private func postApp(_ name: String) -> InstalledApp {
    let path = "/Applications/\(name).app"
    return InstalledApp(
        catalogKey: ApplicationCatalogKey(bundleIdentifier: "com.example.\(name)", canonicalPath: path),
        name: name, executableName: name, bundleID: "com.example.\(name)", version: "1.0",
        path: path, bundleSize: 100, iconPath: nil, vendorToken: "example", productToken: name,
        fileIdentity: nil
    )
}

private func postItem(_ path: String, size: Int64 = 10) -> ResidualItem {
    let inode = path.utf8.reduce(UInt64(1)) { $0 &* 31 &+ UInt64($1) }
    return ResidualItem(
        path: path, name: (path as NSString).lastPathComponent, size: size,
        fileIdentity: FileIdentity(device: 1, inode: inode, kind: .regularFile),
        ownership: .exclusive, associatedApplicationKeys: [], evidence: []
    )
}

private func postResiduals(_ label: String, items: [ResidualItem]) -> AppResidualFiles {
    AppResidualFiles(groups: [ResidualGroup(id: label, label: label, items: items)])
}

private func postSnapshot(_ entries: [(InstalledApp, AppResidualFiles)]) -> ApplicationScanSnapshot {
    let catalog = InstalledApplicationCatalog(applications: entries.map(\.0))
    return ApplicationScanSnapshot(
        catalog: catalog,
        residuals: ResidualDiscoverySnapshot(
            residualsByApplicationKey: Dictionary(uniqueKeysWithValues: entries.map { ($0.0.catalogKey, $0.1) }),
            rootSignatures: [:],
            catalogGeneration: catalog.generation,
            scannedAt: .now,
            enumerationMetrics: ResidualDiscoveryEnumerationMetrics(
                rootEnumerationCounts: [:], vendorEnumerationCounts: [:], launchPlistParseCount: 0,
                candidateAssociationCount: 0, plannedTraversalRootCount: 0
            ),
            candidateFacts: [],
            diagnostics: []
        ),
        startedAt: .now,
        completedAt: .now
    )
}

private func successReport(appRemoved: Bool, residualsRemoved: Int) -> UninstallReport {
    UninstallReport(
        appName: "Target", appRemoved: appRemoved, residualsRemoved: residualsRemoved,
        failures: 0, bytesMovedToTrash: 0
    )
}

/// 第一次扫描立即返回 `initial`；之后的扫描挂起，直到测试调用 `finishPendingScan`。
private actor GatedRescanService: AppUninstalling {
    private let initial: ApplicationScanSnapshot
    private let report: UninstallReport
    private var pending: CheckedContinuation<ApplicationScanSnapshot, Never>?
    private var scanWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private(set) var scanCallCount = 0
    private(set) var submittedPaths: [String] = []

    init(initial: ApplicationScanSnapshot, report: UninstallReport) {
        self.initial = initial
        self.report = report
    }

    func refreshApplications() async {}

    func scanApplications(
        onEvent: (@Sendable (ApplicationScanEvent) -> Void)?
    ) async -> ApplicationScanSnapshot {
        scanCallCount += 1
        let ready = scanWaiters.filter { scanCallCount >= $0.0 }
        scanWaiters.removeAll { scanCallCount >= $0.0 }
        ready.forEach { $0.1.resume() }
        guard scanCallCount > 1 else { return initial }
        return await withCheckedContinuation { pending = $0 }
    }

    func findResiduals(for app: InstalledApp) async -> AppResidualFiles {
        initial.residuals.residuals(for: app.catalogKey)
    }

    func uninstall(app: InstalledApp, residualItems: [ResidualItem]) async -> UninstallReport {
        submittedPaths = residualItems.map(\.path)
        return report
    }

    func waitUntilScanCount(_ count: Int) async {
        guard scanCallCount < count else { return }
        await withCheckedContinuation { scanWaiters.append((count, $0)) }
    }

    func finishPendingScan(with snapshot: ApplicationScanSnapshot) async {
        while pending == nil { await Task.yield() }
        pending?.resume(returning: snapshot)
        pending = nil
    }
}

private final class RecordingSnapshotCache: ApplicationScanSnapshotCaching, @unchecked Sendable {
    private let lock = NSLock()
    private var saves: [ApplicationScanSnapshot] = []
    private var clearCount = 0

    var savedSnapshots: [ApplicationScanSnapshot] { lock.withLock { saves } }
    var clears: Int { lock.withLock { clearCount } }

    func load() -> ApplicationScanSnapshot? { nil }
    func save(_ snapshot: ApplicationScanSnapshot) { lock.withLock { saves.append(snapshot) } }
    func clear() { lock.withLock { clearCount += 1 } }

    func waitUntil(_ predicate: @escaping (RecordingSnapshotCache) -> Bool) async {
        while !predicate(self) {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

private actor CompletionCounter {
    private var completed = 0
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func record(_ event: AppUninstallerScanStateEvent) {
        guard case .completed = event else { return }
        completed += 1
        let ready = waiters.filter { completed >= $0.0 }
        waiters.removeAll { completed >= $0.0 }
        ready.forEach { $0.1.resume() }
    }

    func wait(for count: Int) async {
        guard completed < count else { return }
        await withCheckedContinuation { waiters.append((count, $0)) }
    }
}

private struct PostImmediateIconProvider: ApplicationIconProviding {
    func icon(for app: InstalledApp) async -> NSImage {
        _ = app
        return NSImage(size: NSSize(width: 32, height: 32))
    }
}

@MainActor
@Suite("App uninstaller keeps cached results after uninstall", .timeLimit(.minutes(1)))
struct AppUninstallerPostUninstallCacheTests {
    private let target = postApp("Target")
    private let other = postApp("Other")
    private let keep = postItem("/tmp/target/keep", size: 30)
    private let drop = postItem("/tmp/target/drop", size: 20)
    private let otherItem = postItem("/tmp/other/data", size: 70)

    private var initial: ApplicationScanSnapshot {
        postSnapshot([
            (target, postResiduals("target-residual", items: [keep, drop])),
            (other, postResiduals("other-residual", items: [otherItem])),
        ])
    }

    private func makeViewModel(
        service: GatedRescanService,
        cache: RecordingSnapshotCache,
        counter: CompletionCounter
    ) -> AppUninstallerViewModel {
        AppUninstallerViewModel(
            service: service,
            iconProvider: PostImmediateIconProvider(),
            snapshotCache: cache
        ) { event in
            await counter.record(event)
        }
    }

    @Test("卸载应用后立即显示派生缓存，后台扫描完成后替换")
    func appRemovalShowsDerivedCacheUntilRescan() async throws {
        let service = GatedRescanService(
            initial: initial,
            report: successReport(appRemoved: true, residualsRemoved: 1)
        )
        let cache = RecordingSnapshotCache()
        let counter = CompletionCounter()
        let viewModel = makeViewModel(service: service, cache: cache, counter: counter)
        viewModel.loadApps()
        await counter.wait(for: 1)
        viewModel.selectApp(target)
        viewModel.toggleResidual(drop)

        try await #require(viewModel.uninstall()).value
        await service.waitUntilScanCount(2)

        #expect(viewModel.apps.map(\.catalogKey) == [other.catalogKey])
        #expect(viewModel.isShowingCachedResults)
        #expect(viewModel.associationProgressText == "显示的是上次扫描结果，正在后台更新")
        #expect(viewModel.selectedApp == nil)
        #expect(viewModel.report?.appRemoved == true)
        viewModel.selectApp(other)
        #expect(viewModel.residuals?.groups.first?.id == "other-residual")
        #expect(viewModel.displaySize(for: other) == 170)
        #expect(viewModel.uninstall() == nil)

        await cache.waitUntil { $0.savedSnapshots.count >= 2 }
        let derived = try #require(cache.savedSnapshots.last)
        #expect(derived.catalog.applications.map(\.catalogKey) == [other.catalogKey])
        #expect(cache.clears == 0)

        let fresh = postSnapshot([(other, postResiduals("other-fresh", items: [otherItem]))])
        await service.finishPendingScan(with: fresh)
        await counter.wait(for: 2)
        #expect(!viewModel.isShowingCachedResults)
        #expect(viewModel.phase == .ready)
        #expect(viewModel.selectedApp?.catalogKey == other.catalogKey)
        #expect(viewModel.residuals?.groups.first?.id == "other-fresh")
        await cache.waitUntil { $0.savedSnapshots.count >= 3 }
        #expect(cache.savedSnapshots.last?.residuals.residuals(for: other.catalogKey).groups.first?.id
            == "other-fresh")
    }

    @Test("只删残留后保持选中，显示去掉已删条目的关联文件")
    func residualOnlyRemovalKeepsSelection() async throws {
        let service = GatedRescanService(
            initial: initial,
            report: successReport(appRemoved: false, residualsRemoved: 1)
        )
        let cache = RecordingSnapshotCache()
        let counter = CompletionCounter()
        let viewModel = makeViewModel(service: service, cache: cache, counter: counter)
        viewModel.loadApps()
        await counter.wait(for: 1)
        viewModel.selectApp(target)
        viewModel.toggleResidual(drop)

        try await #require(viewModel.uninstall()).value
        await service.waitUntilScanCount(2)

        #expect(await service.submittedPaths == [drop.path])
        #expect(viewModel.apps.map(\.catalogKey) == [target.catalogKey, other.catalogKey])
        #expect(viewModel.isShowingCachedResults)
        #expect(viewModel.selectedApp?.catalogKey == target.catalogKey)
        #expect(viewModel.residuals?.groups.flatMap(\.items).map(\.path) == [keep.path])
        #expect(viewModel.selectedResidualPaths.isEmpty)
        #expect(viewModel.report?.residualsRemoved == 1)
        #expect(viewModel.uninstall() == nil)

        await cache.waitUntil { $0.savedSnapshots.count >= 2 }
        let derived = try #require(cache.savedSnapshots.last)
        #expect(derived.residuals.residuals(for: target.catalogKey).totalItemCount == 1)

        let fresh = postSnapshot([
            (target, postResiduals("target-fresh", items: [keep])),
            (other, postResiduals("other-residual", items: [otherItem])),
        ])
        await service.finishPendingScan(with: fresh)
        await counter.wait(for: 2)
        #expect(!viewModel.isShowingCachedResults)
        #expect(viewModel.selectedApp?.catalogKey == target.catalogKey)
        #expect(viewModel.residuals?.groups.first?.id == "target-fresh")
    }

    @Test("卸载最后一个应用后不保留空缓存")
    func removingLastAppClearsCache() async throws {
        let service = GatedRescanService(
            initial: postSnapshot([(target, postResiduals("target-residual", items: [keep]))]),
            report: successReport(appRemoved: true, residualsRemoved: 0)
        )
        let cache = RecordingSnapshotCache()
        let counter = CompletionCounter()
        let viewModel = makeViewModel(service: service, cache: cache, counter: counter)
        viewModel.loadApps()
        await counter.wait(for: 1)
        viewModel.selectApp(target)

        try await #require(viewModel.uninstall()).value
        await service.waitUntilScanCount(2)

        #expect(viewModel.apps.isEmpty)
        #expect(!viewModel.isShowingCachedResults)
        #expect(viewModel.selectedApp == nil)
        await cache.waitUntil { $0.clears >= 1 }
        #expect(cache.savedSnapshots.count == 1)

        await service.finishPendingScan(with: postSnapshot([]))
        await counter.wait(for: 2)
        #expect(viewModel.isApplicationListUnavailable)
    }
}
