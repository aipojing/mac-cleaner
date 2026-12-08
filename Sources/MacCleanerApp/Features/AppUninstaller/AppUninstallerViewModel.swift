import AppKit
import Foundation
import MacCleanerCore

protocol ApplicationIconProviding: Sendable {
    func icon(for app: InstalledApp) async -> NSImage
}

struct WorkspaceApplicationIconProvider: ApplicationIconProviding {
    func icon(for app: InstalledApp) async -> NSImage {
        // 列表可见时就要显示图标；utility 会被同时进行的全盘关联扫描饿住。
        let loaded = await Task.detached(priority: .userInitiated) {
            LoadedApplicationIcon(
                image: NSWorkspace.shared.icon(forFile: app.path)
            )
        }.value
        return loaded.image
    }
}

private struct LoadedApplicationIcon: @unchecked Sendable {
    let image: NSImage
}

enum AppUninstallerScanStateEvent: Sendable, Equatable {
    case discovered(ApplicationCatalogKey)
    case associationProgress(completed: Int, total: Int)
    case completed(UUID)
    case staleCompletionRejected(UUID)
    case iconLoaded(ApplicationCatalogKey)
    case staleIconCompletionRejected(ApplicationCatalogKey)
    case diskCacheShown
    /// 卸载进行中到达的扫描完成：暂存，卸载成功则丢弃，失败则随后应用。
    case completionDeferredByUninstall(UUID)
}

/// 卸载期间到达的扫描完成结果。
private struct DeferredScanCompletion {
    let snapshot: ApplicationScanSnapshot
    let generation: UUID
    let requestID: UUID
}

@Observable
@MainActor
final class AppUninstallerViewModel {
    typealias ScanStateObserver = @MainActor @Sendable (
        AppUninstallerScanStateEvent
    ) async -> Void

    enum AppListSortMode: String, CaseIterable, Identifiable {
        case name
        case size

        var id: String { rawValue }
        var title: String {
            switch self {
            case .name: return "名称"
            case .size: return "大小"
            }
        }
    }

    enum Phase: Equatable {
        case idle
        case loadingApps
        case ready
        case uninstalling
    }

    var phase: Phase = .idle
    var apps: [InstalledApp] = []
    var selectedApp: InstalledApp?
    var residuals: AppResidualFiles?
    var selectedResidualPaths: Set<String> = []
    var searchText = ""
    var sortMode: AppListSortMode = .name
    var report: UninstallReport?
    private(set) var applicationSnapshot: ApplicationScanSnapshot?
    /// 上一次完整扫描的结果。离开页面后仍保留，再次进入时先显示它，同时在后台重新扫描。
    private var cachedSnapshot: ApplicationScanSnapshot?
    private let snapshotCache: (any ApplicationScanSnapshotCaching)?
    private var didRequestDiskCache = false
    private var diskCacheWrite: Task<Void, Never>?
    private(set) var associationProgressCompleted = 0
    private(set) var associationProgressTotal = 0

    private let service: any AppUninstalling
    private let iconProvider: any ApplicationIconProviding
    private let iconLoadLimiter = AsyncLimiter(limit: AppUninstallerViewModel.iconLoadConcurrencyLimit)
    private let scanStateObserver: ScanStateObserver?
    private let fallbackIcon = NSImage(systemSymbolName: "app", accessibilityDescription: nil)
        ?? NSImage(size: NSSize(width: 32, height: 32))
    /// 已加载的图标跨页面会话保留（catalogKey 含规范路径，路径变化即新键）；
    /// 扫描完成时剔除已不在目录中的应用。
    private var iconsByCatalogKey: [ApplicationCatalogKey: NSImage] = [:]
    private var iconLoadTasks: [ApplicationCatalogKey: Task<Void, Never>] = [:]
    private var iconSessionRequestID: UUID?
    private var loadAppsTask: Task<Void, Never>?
    private var loadAppsRequestID: UUID?
    private var refreshTask: Task<Void, Never>?
    private var refreshRequestID: UUID?
    private var reloadAfterRefresh = false
    private var sessionGeneration = UUID()
    private var uninstallTask: Task<Void, Never>?
    private var uninstallRequestID: UUID?
    private var deferredScanCompletion: DeferredScanCompletion?

    static let iconLoadConcurrencyLimit = 8

    init(
        service: any AppUninstalling = AppUninstallerService(),
        iconProvider: any ApplicationIconProviding = WorkspaceApplicationIconProvider(),
        snapshotCache: (any ApplicationScanSnapshotCaching)? = nil,
        scanStateObserver: ScanStateObserver? = nil
    ) {
        self.snapshotCache = snapshotCache
        self.service = service
        self.iconProvider = iconProvider
        self.scanStateObserver = scanStateObserver
    }

    var filteredApps: [InstalledApp] {
        let query = Self.normalizedSearchText(searchText)
        guard !query.isEmpty else { return sorted(apps) }
        return sorted(apps.filter { app in
            [app.name, app.bundleID, app.executableName ?? ""]
                .contains { Self.normalizedSearchText($0).contains(query) }
        })
    }

    /// 名称顺序即扫描给出的顺序；按大小时大的在前，大小相同保持名称顺序。
    private func sorted(_ apps: [InstalledApp]) -> [InstalledApp] {
        guard sortMode == .size else { return apps }
        let sized: [(offset: Int, app: InstalledApp, size: Int64)] = apps.enumerated().map {
            (offset: $0.offset, app: $0.element, size: displaySize(for: $0.element))
        }
        let ordered = sized.sorted { lhs, rhs in
            lhs.size == rhs.size ? lhs.offset < rhs.offset : lhs.size > rhs.size
        }
        return ordered.map { $0.app }
    }

    var associationProgressText: String? {
        guard phase == .loadingApps, !apps.isEmpty else { return nil }
        if isShowingCachedResults {
            return "显示的是上次扫描结果，正在后台更新"
        }
        if associationProgressTotal > 0, associationProgressCompleted == 0 {
            return "正在统计 \(associationProgressTotal) 个应用的关联资源，约需一分钟"
        }
        if associationProgressTotal > 0 {
            return "正在扫描应用关联资源 \(associationProgressCompleted)/\(associationProgressTotal)"
        }
        return "正在扫描应用关联资源"
    }

    /// 扫描已结束但一个应用也没有：给出说明和重试入口，而不是空白列表。
    var isApplicationListUnavailable: Bool {
        phase == .ready && apps.isEmpty
    }

    /// 当前列表来自上次扫描（或卸载后派生），新的扫描还没完成。
    /// 此时仍可卸载：删除前 service 按扫描时记录的文件身份逐项重新校验。
    var isShowingCachedResults: Bool {
        applicationSnapshot == nil && cachedSnapshot != nil && phase == .loadingApps
    }

    private var displaySnapshot: ApplicationScanSnapshot? {
        applicationSnapshot ?? cachedSnapshot
    }

    var isUninstalling: Bool {
        phase == .uninstalling
    }

    func loadApps() {
        if refreshTask != nil {
            reloadAfterRefresh = true
            phase = .loadingApps
            showCachedApplicationsIfNeeded()
            loadDiskCacheIfNeeded()
            return
        }
        if applicationSnapshot != nil {
            phase = .ready
            return
        }
        guard loadAppsTask == nil else { return }

        apps = []
        selectedApp = nil
        residuals = nil
        selectedResidualPaths = []
        associationProgressCompleted = 0
        associationProgressTotal = 0
        phase = .loadingApps
        showCachedApplicationsIfNeeded()
        loadDiskCacheIfNeeded()

        let requestID = UUID()
        let generation = sessionGeneration
        loadAppsRequestID = requestID
        let pair = AsyncStream.makeStream(of: ApplicationScanEvent.self)
        let eventConsumer = Task { [weak self] in
            for await event in pair.stream {
                guard let self else { return }
                await self.receiveScanEvent(
                    event,
                    generation: generation,
                    requestID: requestID
                )
            }
        }
        let service = service

        loadAppsTask = Task { [weak self] in
            let snapshot = await withTaskCancellationHandler {
                await service.scanApplications { event in
                    pair.continuation.yield(event)
                }
            } onCancel: {
                pair.continuation.finish()
            }
            pair.continuation.finish()
            await eventConsumer.value

            guard let self else { return }
            await self.finishScan(
                snapshot,
                generation: generation,
                requestID: requestID
            )
        }
    }

    /// 先显示上次结果，并立即为这些应用调度图标，不等后台扫描的 discovered 事件。
    private func showCachedApplicationsIfNeeded() {
        guard apps.isEmpty, let cachedSnapshot else { return }
        apps = cachedSnapshot.catalog.applications
        apps.forEach(scheduleIconIfNeeded)
    }

    /// 启动后第一次进入：从磁盘读上次的结果，读到时新扫描还没完成就先展示它。
    private func loadDiskCacheIfNeeded() {
        guard cachedSnapshot == nil, !didRequestDiskCache, let snapshotCache else { return }
        didRequestDiskCache = true
        Task { [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) {
                snapshotCache.load()
            }.value
            guard let self, let loaded,
                  self.cachedSnapshot == nil,
                  self.applicationSnapshot == nil
            else { return }
            self.cachedSnapshot = loaded
            self.showCachedApplicationsIfNeeded()
            if let selected = self.selectedApp, self.residuals == nil,
               loaded.catalog.byKey[selected.catalogKey] != nil {
                self.residuals = loaded.residuals.residuals(for: selected.catalogKey)
            }
            await self.scanStateObserver?(.diskCacheShown)
        }
    }

    /// 显式刷新会废弃旧 generation，等待 service stores 无效化后再扫描。
    func refreshApps() {
        beginServiceRefresh(reloadAfterRefresh: true, clearReport: true)
    }

    /// 页面会话结束会立即释放所有 snapshot/UI 状态，并同步废弃 service stores。
    @discardableResult
    func endSession() -> Task<Void, Never> {
        beginServiceRefresh(reloadAfterRefresh: false, clearReport: true)
    }

    @discardableResult
    private func beginServiceRefresh(
        reloadAfterRefresh: Bool,
        clearReport: Bool
    ) -> Task<Void, Never> {
        invalidateSession(clearReport: clearReport)
        let requestID = UUID()
        let generation = sessionGeneration
        refreshRequestID = requestID
        self.reloadAfterRefresh = reloadAfterRefresh
        let service = service
        let task = Task { [weak self] in
            await service.refreshApplications()
            guard let self,
                  !Task.isCancelled,
                  self.sessionGeneration == generation,
                  self.refreshRequestID == requestID
            else { return }
            let shouldReload = self.reloadAfterRefresh
            self.refreshRequestID = nil
            self.refreshTask = nil
            self.reloadAfterRefresh = false
            if shouldReload {
                self.loadApps()
            }
        }
        refreshTask = task
        return task
    }

    func selectApp(_ app: InstalledApp) {
        guard !isUninstalling else { return }
        let selected = displaySnapshot?.catalog.byKey[app.catalogKey]
            ?? apps.first(where: { $0.catalogKey == app.catalogKey })
            ?? app
        selectedApp = selected
        selectedResidualPaths = []
        report = nil
        if let applicationSnapshot {
            residuals = applicationSnapshot.residuals.residuals(for: selected.catalogKey)
            phase = .ready
        } else {
            residuals = cachedSnapshot?.catalog.byKey[selected.catalogKey] == nil
                ? nil
                : cachedSnapshot?.residuals.residuals(for: selected.catalogKey)
            phase = loadAppsTask == nil && refreshTask == nil ? .ready : .loadingApps
        }
    }

    func selectAppForTesting(_ app: InstalledApp) async {
        selectApp(app)
    }

    func selectAppFromURL(_ url: URL) {
        guard !isUninstalling else { return }
        let path = url.standardizedFileURL.path
        guard (path as NSString).pathExtension.caseInsensitiveCompare("app") == .orderedSame,
              let match = apps.first(where: {
                  URL(fileURLWithPath: $0.path).standardizedFileURL.path == path
              })
        else { return }
        selectApp(match)
    }

    func toggleResidual(_ item: ResidualItem) {
        guard !isUninstalling, item.canSelectIndividually else { return }
        if selectedResidualPaths.contains(item.path) {
            selectedResidualPaths.remove(item.path)
        } else {
            selectedResidualPaths.insert(item.path)
        }
    }

    func canSelect(_ item: ResidualItem) -> Bool {
        item.canSelectIndividually
    }

    func isResidualSelected(_ item: ResidualItem) -> Bool {
        selectedResidualPaths.contains(item.path)
    }

    private var bulkSelectableResidualPaths: Set<String> {
        guard let residuals else { return [] }
        return Set(
            residuals.groups.flatMap(\.items)
                .filter(\.canBulkSelect)
                .map(\.path)
        )
    }

    private var individuallySelectableResidualPaths: Set<String> {
        guard let residuals else { return [] }
        return Set(
            residuals.groups.flatMap(\.items)
                .filter(\.canSelectIndividually)
                .map(\.path)
        )
    }

    var selectableResidualCount: Int {
        individuallySelectableResidualPaths.count
    }

    var selectedSelectableResidualCount: Int {
        selectedResidualPaths.intersection(individuallySelectableResidualPaths).count
    }

    var bulkSelectableResidualCount: Int {
        bulkSelectableResidualPaths.count
    }

    var selectedBulkResidualCount: Int {
        selectedResidualPaths.intersection(bulkSelectableResidualPaths).count
    }

    var bulkSelectionActionTitle: String {
        areAllBulkSelectableResidualsSelected ? "取消选择专属项" : "选择专属项"
    }

    var hasBulkSelectableResiduals: Bool {
        !bulkSelectableResidualPaths.isEmpty
    }

    var areAllBulkSelectableResidualsSelected: Bool {
        areAllSelected(bulkSelectableResidualPaths)
    }

    /// “选择专属项”：只勾选/取消有文件身份的专属条目。
    func toggleBulkSelectableResiduals() {
        toggleSelection(of: bulkSelectableResidualPaths)
    }

    /// “全选”范围：有文件身份且不与其他已安装应用共用的条目。
    func isInSelectAllScope(_ item: ResidualItem) -> Bool {
        item.canSelectIndividually && item.ownership != .shared
    }

    private var selectAllScopeResidualPaths: Set<String> {
        guard let residuals else { return [] }
        return Set(
            residuals.groups.flatMap(\.items)
                .filter(isInSelectAllScope)
                .map(\.path)
        )
    }

    var hasSelectAllScopeResiduals: Bool {
        !selectAllScopeResidualPaths.isEmpty
    }

    var areAllSelectAllScopeResidualsSelected: Bool {
        areAllSelected(selectAllScopeResidualPaths)
    }

    /// 顶部全选控件的三态。
    var selectAllScopeSelectionState: SelectionState {
        selectionState(of: selectAllScopeResidualPaths)
    }

    /// 左侧全选控件：只作用于全选范围内的条目，手动勾选的共用条目不受影响；
    /// 部分已选时点击补齐全选。
    func toggleSelectAllScopeResiduals() {
        toggleSelection(of: selectAllScopeResidualPaths)
    }

    private func selectAllScopePaths(in group: ResidualGroup) -> Set<String> {
        Set(group.items.filter(isInSelectAllScope).map(\.path))
    }

    func hasSelectAllScopeResiduals(in group: ResidualGroup) -> Bool {
        !selectAllScopePaths(in: group).isEmpty
    }

    /// 分组标题勾选控件的三态，范围规则与顶部全选一致。
    func selectAllScopeSelectionState(in group: ResidualGroup) -> SelectionState {
        selectionState(of: selectAllScopePaths(in: group))
    }

    /// 全选/取消本组全选范围内的条目，不影响其他分组与共用条目。
    func toggleSelectAllScopeResiduals(in group: ResidualGroup) {
        toggleSelection(of: selectAllScopePaths(in: group))
    }

    private func selectionState(of paths: Set<String>) -> SelectionState {
        SelectionState.of(
            selected: paths.intersection(selectedResidualPaths).count,
            total: paths.count
        )
    }

    private func areAllSelected(_ paths: Set<String>) -> Bool {
        !paths.isEmpty && paths.isSubset(of: selectedResidualPaths)
    }

    private func toggleSelection(of paths: Set<String>) {
        guard !isUninstalling, !paths.isEmpty else { return }
        if paths.isSubset(of: selectedResidualPaths) {
            selectedResidualPaths.subtract(paths)
        } else {
            selectedResidualPaths.formUnion(paths)
        }
    }

    func displaySize(for app: InstalledApp) -> Int64 {
        app.bundleSize
            + (displaySnapshot?.residuals.residuals(for: app.catalogKey).totalSize ?? 0)
    }

    func hasScannedResidualTotal(for app: InstalledApp) -> Bool {
        displaySnapshot?.catalog.byKey[app.catalogKey] != nil
    }

    var selectedResidualSize: Int64 {
        guard let residuals else { return 0 }
        return residuals.groups.flatMap(\.items)
            .filter { selectedResidualPaths.contains($0.path) }
            .reduce(0) { $0 + $1.size }
    }

    @discardableResult
    func uninstall() -> Task<Void, Never>? {
        guard uninstallTask == nil,
              let app = selectedApp,
              let residuals
        else { return nil }

        let selected = residuals.groups.flatMap(\.items)
            .filter {
                selectedResidualPaths.contains($0.path) && $0.canSelectIndividually
            }
        // 派生缓存以卸载前显示的那份结果为基础，卸载期间不会被替换。
        let baseSnapshot = displaySnapshot
        let requestID = UUID()
        let generation = sessionGeneration
        uninstallRequestID = requestID
        phase = .uninstalling
        let service = service

        let task = Task { [weak self] in
            let result = await service.uninstall(app: app, residualItems: selected)
            guard let self,
                  self.sessionGeneration == generation,
                  self.uninstallRequestID == requestID
            else { return }
            await self.finishUninstall(
                result,
                app: app,
                baseSnapshot: baseSnapshot,
                submittedResidualPaths: Set(selected.map(\.path))
            )
        }
        uninstallTask = task
        return task
    }

    private func finishUninstall(
        _ result: UninstallReport,
        app: InstalledApp,
        baseSnapshot: ApplicationScanSnapshot?,
        submittedResidualPaths: Set<String>
    ) async {
        uninstallRequestID = nil
        uninstallTask = nil
        report = result
        let deferred = deferredScanCompletion
        deferredScanCompletion = nil
        guard result.appRemoved || result.residualsRemoved > 0 else {
            phase = loadAppsTask == nil && refreshTask == nil ? .ready : .loadingApps
            if let deferred {
                await finishScan(
                    deferred.snapshot,
                    generation: deferred.generation,
                    requestID: deferred.requestID
                )
            }
            return
        }
        showDerivedResults(
            from: baseSnapshot,
            afterUninstalling: app,
            report: result,
            submittedResidualPaths: submittedResidualPaths
        )
    }

    /// 卸载成功后不丢弃缓存：从卸载前的结果派生出新快照先行展示，同时后台重新扫描。
    private func showDerivedResults(
        from baseSnapshot: ApplicationScanSnapshot?,
        afterUninstalling app: InstalledApp,
        report: UninstallReport,
        submittedResidualPaths: Set<String>
    ) {
        let derived = baseSnapshot?.applyingUninstall(
            of: app.catalogKey,
            report: report,
            submittedResidualPaths: submittedResidualPaths
        )
        let retained = derived.flatMap { $0.catalog.applications.isEmpty ? nil : $0 }
        cachedSnapshot = retained
        persistToDiskCache(retained)
        invalidateSession(clearReport: false)
        loadApps()
        if let retained, let kept = retained.catalog.byKey[app.catalogKey] {
            selectedApp = kept
            residuals = retained.residuals.residuals(for: kept.catalogKey)
        }
    }

    /// 按调用顺序串行写入磁盘缓存；nil 表示清除。
    private func persistToDiskCache(_ snapshot: ApplicationScanSnapshot?) {
        guard let snapshotCache else { return }
        let previous = diskCacheWrite
        diskCacheWrite = Task.detached(priority: .utility) {
            await previous?.value
            if let snapshot {
                snapshotCache.save(snapshot)
            } else {
                snapshotCache.clear()
            }
        }
    }

    /// SwiftUI render path: dictionary lookup only; path-based work happens at scan ingestion.
    func cachedIcon(for app: InstalledApp) -> NSImage {
        iconsByCatalogKey[app.catalogKey] ?? fallbackIcon
    }

    private func receiveScanEvent(
        _ event: ApplicationScanEvent,
        generation: UUID,
        requestID: UUID
    ) async {
        guard generation == sessionGeneration,
              requestID == loadAppsRequestID
        else { return }

        switch event {
        case .discovered(let app):
            if let index = apps.firstIndex(where: { $0.catalogKey == app.catalogKey }) {
                apps[index] = app
            } else {
                apps.append(app)
            }
            await scanStateObserver?(.discovered(app.catalogKey))
            scheduleIconIfNeeded(for: app)

        case .appSizeUpdated(let key, let size):
            if let index = apps.firstIndex(where: { $0.catalogKey == key }) {
                let updated = Self.copy(apps[index], bundleSize: size)
                apps[index] = updated
                if selectedApp?.catalogKey == key {
                    selectedApp = updated
                }
            }

        case .associationProgress(let completed, let total):
            associationProgressCompleted = completed
            associationProgressTotal = total
            await scanStateObserver?(
                .associationProgress(completed: completed, total: total)
            )
        }
    }

    private func finishScan(
        _ snapshot: ApplicationScanSnapshot,
        generation: UUID,
        requestID: UUID
    ) async {
        guard !Task.isCancelled,
              generation == sessionGeneration,
              requestID == loadAppsRequestID
        else {
            await scanStateObserver?(.staleCompletionRejected(requestID))
            return
        }
        // 卸载进行中不覆盖卸载状态；service 卸载成功后会取消在途扫描（返回空结果）。
        if uninstallRequestID != nil {
            deferredScanCompletion = DeferredScanCompletion(
                snapshot: snapshot,
                generation: generation,
                requestID: requestID
            )
            await scanStateObserver?(.completionDeferredByUninstall(requestID))
            return
        }

        let selectedKey = selectedApp?.catalogKey
        applicationSnapshot = snapshot
        if !snapshot.catalog.applications.isEmpty {
            cachedSnapshot = snapshot
            persistToDiskCache(snapshot)
        }
        apps = snapshot.catalog.applications
        iconsByCatalogKey = iconsByCatalogKey.filter { snapshot.catalog.byKey[$0.key] != nil }
        apps.forEach(scheduleIconIfNeeded)
        associationProgressCompleted = apps.count
        associationProgressTotal = apps.count
        loadAppsTask = nil
        loadAppsRequestID = nil
        phase = .ready

        if let selectedKey,
           let selected = snapshot.catalog.byKey[selectedKey] {
            selectedApp = selected
            residuals = snapshot.residuals.residuals(for: selectedKey)
            selectedResidualPaths = []
        } else if selectedKey != nil {
            selectedApp = nil
            residuals = nil
            selectedResidualPaths = []
        }
        await scanStateObserver?(.completed(snapshot.catalog.generation))
    }

    private func invalidateSession(clearReport: Bool) {
        sessionGeneration = UUID()
        uninstallRequestID = nil
        uninstallTask = nil
        deferredScanCompletion = nil
        refreshRequestID = nil
        refreshTask?.cancel()
        refreshTask = nil
        reloadAfterRefresh = false
        loadAppsRequestID = nil
        loadAppsTask?.cancel()
        loadAppsTask = nil
        applicationSnapshot = nil
        iconSessionRequestID = nil
        iconLoadTasks.values.forEach { $0.cancel() }
        iconLoadTasks.removeAll(keepingCapacity: false)
        apps = []
        selectedApp = nil
        residuals = nil
        selectedResidualPaths = []
        associationProgressCompleted = 0
        associationProgressTotal = 0
        if clearReport { report = nil }
        phase = .idle
    }

    /// 图标会话：在途取图只能写回发起它的会话，会话结束后完成的结果被拒绝；
    /// 已写入的图标与会话无关，跨会话保留。
    private func currentIconSessionID() -> UUID {
        if let iconSessionRequestID { return iconSessionRequestID }
        let id = UUID()
        iconSessionRequestID = id
        return id
    }

    private func scheduleIconIfNeeded(for app: InstalledApp) {
        let key = app.catalogKey
        guard iconsByCatalogKey[key] == nil,
              iconLoadTasks[key] == nil
        else { return }
        let generation = sessionGeneration
        let requestID = currentIconSessionID()

        let iconProvider = iconProvider
        let iconLoadLimiter = iconLoadLimiter
        iconLoadTasks[key] = Task { [weak self] in
            do {
                let loaded = try await iconLoadLimiter.withPermit {
                    LoadedApplicationIcon(image: await iconProvider.icon(for: app))
                }
                guard let self else { return }
                await self.finishIconLoad(
                    loaded.image,
                    for: key,
                    generation: generation,
                    requestID: requestID
                )
            } catch is CancellationError {
                // Session invalidation owns cleanup; cancelled queued work does no I/O.
            } catch {
                // Icon loading is best-effort and the render path keeps its fallback icon.
            }
        }
    }

    private func finishIconLoad(
        _ image: NSImage,
        for key: ApplicationCatalogKey,
        generation: UUID,
        requestID: UUID
    ) async {
        guard generation == sessionGeneration,
              requestID == iconSessionRequestID
        else {
            await scanStateObserver?(.staleIconCompletionRejected(key))
            return
        }
        iconLoadTasks[key] = nil
        iconsByCatalogKey[key] = image
        await scanStateObserver?(.iconLoaded(key))
    }

    private static func normalizedSearchText(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(
                options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                locale: Locale(identifier: "en_US_POSIX")
            )
            .lowercased(with: Locale(identifier: "en_US_POSIX"))
    }

    private static func copy(_ app: InstalledApp, bundleSize: Int64) -> InstalledApp {
        InstalledApp(
            id: app.id,
            catalogKey: app.catalogKey,
            name: app.name,
            executableName: app.executableName,
            bundleID: app.bundleID,
            version: app.version,
            path: app.path,
            bundleSize: bundleSize,
            iconPath: app.iconPath,
            vendorToken: app.vendorToken,
            productToken: app.productToken,
            fileIdentity: app.fileIdentity
        )
    }
}
