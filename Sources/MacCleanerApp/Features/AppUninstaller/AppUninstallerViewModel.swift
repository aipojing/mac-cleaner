import AppKit
import Foundation
import MacCleanerCore

private final class WeakAppUninstallerViewModel: @unchecked Sendable {
    weak var value: AppUninstallerViewModel?

    @MainActor
    init(_ value: AppUninstallerViewModel) {
        self.value = value
    }
}

@Observable
@MainActor
final class AppUninstallerViewModel {
    enum Phase {
        case idle
        case loadingApps
        case ready
        case scanningResiduals
        case uninstalling
    }

    var phase: Phase = .idle
    var apps: [InstalledApp] = []
    var selectedApp: InstalledApp?
    var residuals: AppResidualFiles?
    private var residualTotalsByApplicationKey: [ApplicationCatalogKey: Int64] = [:]
    private var residualCacheByApplicationKey: [ApplicationCatalogKey: AppResidualFiles] = [:]
    var selectedResidualPaths: Set<String> = []
    var searchText = ""
    var report: UninstallReport?
    private(set) var residualPrefetchCompleted = 0
    private(set) var residualPrefetchTotal = 0

    private let service: any AppUninstalling
    private var loadAppsTask: Task<Void, Never>?
    private var residualsTask: Task<Void, Never>?
    private var residualScanTasksByApplicationKey: [
        ApplicationCatalogKey: Task<AppResidualFiles, Never>
    ] = [:]
    private var scanGeneration = UUID()

    init(service: any AppUninstalling = AppUninstallerService()) {
        self.service = service
    }

    var filteredApps: [InstalledApp] {
        if searchText.isEmpty { return apps }
        let query = searchText.lowercased()
        return apps.filter {
            $0.name.lowercased().contains(query) || $0.bundleID.lowercased().contains(query)
        }
    }

    var isPrefetchingResidualTotals: Bool {
        residualPrefetchTotal > 0 && residualPrefetchCompleted < residualPrefetchTotal
    }

    func loadApps() {
        guard loadAppsTask == nil else { return }
        residualsTask?.cancel()
        residualsTask = nil
        residualScanTasksByApplicationKey.values.forEach { $0.cancel() }
        residualScanTasksByApplicationKey = [:]
        residualTotalsByApplicationKey = [:]
        residualCacheByApplicationKey = [:]
        apps = []
        residualPrefetchCompleted = 0
        residualPrefetchTotal = 0
        phase = .loadingApps

        let generation = UUID()
        scanGeneration = generation
        let service = self.service
        let weakViewModel = WeakAppUninstallerViewModel(self)
        loadAppsTask = Task {
            let snapshot = await service.scanApplications { event in
                Task { @MainActor in
                    weakViewModel.value?.applyScanEvent(event, generation: generation)
                }
            }
            guard let self = weakViewModel.value,
                  !Task.isCancelled,
                  self.scanGeneration == generation else { return }
            self.apply(snapshot: snapshot)
            self.phase = .ready
            self.loadAppsTask = nil
        }
    }

    private func applyScanEvent(_ event: ApplicationScanEvent, generation: UUID) {
        guard scanGeneration == generation else { return }
        switch event {
        case .discovered(let app):
            guard !apps.contains(where: { $0.catalogKey == app.catalogKey }) else { return }
            apps.append(app)
        case .appSizeUpdated:
            // Catalog snapshot 会在完成时提交最终不可变 InstalledApp；这里只保留
            // 事件语义，不用占位对象覆盖身份和其他 bundle 元数据。
            break
        case .associationProgress(let completed, let total):
            residualPrefetchCompleted = min(max(0, completed), max(0, total))
            residualPrefetchTotal = max(0, total)
        }
    }

    private func apply(snapshot: ApplicationScanSnapshot) {
        apps = snapshot.catalog.applications
        residualCacheByApplicationKey = snapshot.residuals.residualsByApplicationKey
        residualTotalsByApplicationKey = Dictionary(uniqueKeysWithValues: apps.map { app in
            let files = snapshot.residuals.residuals(for: app.catalogKey)
            return (app.catalogKey, files.totalSize)
        })
        residualPrefetchTotal = apps.count
        residualPrefetchCompleted = apps.count
    }

    /// 兼容 View 生命周期命名：取消当前页面 waiter，不会取消 service 内其他
    /// caller 共享的 composite build。
    func stopBackgroundResidualPrefetch() {
        scanGeneration = UUID()
        loadAppsTask?.cancel()
        loadAppsTask = nil
        residualsTask?.cancel()
        residualsTask = nil
        residualScanTasksByApplicationKey.values.forEach { $0.cancel() }
        residualScanTasksByApplicationKey = [:]
    }

    func selectApp(_ app: InstalledApp) {
        beginSelection(app)
        if let cached = residualCacheByApplicationKey[app.catalogKey] {
            applyResiduals(cached, for: app)
            return
        }
        residualsTask = Task { await loadResiduals(for: app) }
    }

    func selectAppForTesting(_ app: InstalledApp) async {
        beginSelection(app)
        if let cached = residualCacheByApplicationKey[app.catalogKey] {
            applyResiduals(cached, for: app)
            return
        }
        await loadResiduals(for: app)
    }

    private func beginSelection(_ app: InstalledApp) {
        residualsTask?.cancel()
        residualsTask = nil
        selectedApp = app
        residuals = nil
        selectedResidualPaths = []
        report = nil
        phase = .scanningResiduals
    }

    private func loadResiduals(for app: InstalledApp) async {
        let result = await cachedResiduals(for: app)
        guard !Task.isCancelled, selectedApp == app else { return }
        applyResiduals(result, for: app)
    }

    private func applyResiduals(_ result: AppResidualFiles, for app: InstalledApp) {
        guard selectedApp == app else { return }
        residuals = result
        selectedResidualPaths = []
        phase = .ready
    }

    private func cachedResiduals(for app: InstalledApp) async -> AppResidualFiles {
        if let cached = residualCacheByApplicationKey[app.catalogKey] { return cached }

        let scanTask: Task<AppResidualFiles, Never>
        if let inFlight = residualScanTasksByApplicationKey[app.catalogKey] {
            scanTask = inFlight
        } else {
            let service = service
            scanTask = Task.detached(priority: .utility) {
                await service.findResiduals(for: app)
            }
            residualScanTasksByApplicationKey[app.catalogKey] = scanTask
        }

        let result = await scanTask.value
        residualScanTasksByApplicationKey.removeValue(forKey: app.catalogKey)
        residualCacheByApplicationKey[app.catalogKey] = result
        residualTotalsByApplicationKey[app.catalogKey] = result.totalSize
        return result
    }

    func selectAppFromURL(_ url: URL) {
        let path = url.path
        guard path.hasSuffix(".app"),
              let match = apps.first(where: { $0.path == path })
        else { return }
        selectApp(match)
    }

    func toggleResidual(_ item: ResidualItem) {
        // 非 exclusive 条目可由用户逐项明确确认；只有身份缺失时完全拒绝。
        guard item.fileIdentity != nil else { return }
        if selectedResidualPaths.contains(item.path) {
            selectedResidualPaths.remove(item.path)
        } else {
            selectedResidualPaths.insert(item.path)
        }
    }

    func canSelect(_ item: ResidualItem) -> Bool {
        item.fileIdentity != nil
    }

    func isResidualSelected(_ item: ResidualItem) -> Bool {
        selectedResidualPaths.contains(item.path)
    }

    private var selectableResidualPaths: Set<String> {
        guard let residuals else { return [] }
        return Set(
            residuals.groups.flatMap(\.items)
                .filter(\.canBulkSelect)
                .map(\.path)
        )
    }

    var selectableResidualCount: Int {
        selectableResidualPaths.count
    }

    var selectedSelectableResidualCount: Int {
        selectedResidualPaths.intersection(selectableResidualPaths).count
    }

    var hasSelectableResiduals: Bool {
        !selectableResidualPaths.isEmpty
    }

    var areAllSelectableResidualsSelected: Bool {
        let selectablePaths = selectableResidualPaths
        return !selectablePaths.isEmpty && selectablePaths.isSubset(of: selectedResidualPaths)
    }

    func toggleSelectAllResiduals() {
        let selectablePaths = selectableResidualPaths
        guard !selectablePaths.isEmpty else { return }

        if selectablePaths.isSubset(of: selectedResidualPaths) {
            selectedResidualPaths.subtract(selectablePaths)
        } else {
            selectedResidualPaths.formUnion(selectablePaths)
        }
    }

    func displaySize(for app: InstalledApp) -> Int64 {
        app.bundleSize + (residualTotalsByApplicationKey[app.catalogKey] ?? 0)
    }

    func hasScannedResidualTotal(for app: InstalledApp) -> Bool {
        residualTotalsByApplicationKey[app.catalogKey] != nil
    }

    var selectedResidualSize: Int64 {
        guard let residuals else { return 0 }
        return residuals.groups.flatMap(\.items)
            .filter { selectedResidualPaths.contains($0.path) }
            .reduce(0) { $0 + $1.size }
    }

    func uninstall() {
        guard let app = selectedApp, let residuals else { return }
        phase = .uninstalling

        let selected = residuals.groups.flatMap(\.items)
            .filter { selectedResidualPaths.contains($0.path) }
        let service = self.service
        Task {
            let result = await service.uninstall(app: app, residualItems: selected)
            report = result
            apps.removeAll { $0.catalogKey == app.catalogKey }
            residualTotalsByApplicationKey.removeValue(forKey: app.catalogKey)
            residualCacheByApplicationKey.removeValue(forKey: app.catalogKey)
            selectedApp = nil
            self.residuals = nil
            phase = .ready
        }
    }

    func appIcon(for app: InstalledApp) -> NSImage {
        NSWorkspace.shared.icon(forFile: app.path)
    }
}
