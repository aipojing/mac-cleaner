import AppKit
import Foundation
import MacCleanerCore

enum AppUninstallerResidualCacheEvent: Sendable {
    case requestSelected(
        appID: UUID,
        generation: UUID,
        requestID: UUID,
        created: Bool
    )
    case requestCompleted(
        appID: UUID,
        generation: UUID,
        requestID: UUID,
        published: Bool
    )
}

/// 仅保存关联文件的展示总计；删除前的具体文件清单始终重新扫描并校验身份。
private final class AppUninstallerResidualTotalStore {
    private struct Entry: Codable {
        let path: String
        let bundleSize: Int64
        let residualSize: Int64
        let savedAt: Date
    }

    private let defaults: UserDefaults
    private let key = "appUninstaller.residualTotals.v1"
    private let validity: TimeInterval = 24 * 60 * 60

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func cachedResidualTotal(for app: InstalledApp, now: Date = .now) -> Int64? {
        guard let entry = entries()[cacheKey(for: app)],
              entry.path == app.path,
              entry.bundleSize == app.bundleSize,
              now.timeIntervalSince(entry.savedAt) < validity
        else { return nil }
        return entry.residualSize
    }

    func save(residualTotal: Int64, for app: InstalledApp, now: Date = .now) {
        var savedEntries = entries()
        savedEntries[cacheKey(for: app)] = Entry(
            path: app.path,
            bundleSize: app.bundleSize,
            residualSize: residualTotal,
            savedAt: now
        )
        persist(savedEntries)
    }

    func removeAll() {
        defaults.removeObject(forKey: key)
    }

    private func cacheKey(for app: InstalledApp) -> String {
        "\(app.bundleID)|\(app.path)"
    }

    private func entries() -> [String: Entry] {
        guard let data = defaults.data(forKey: key),
              let savedEntries = try? JSONDecoder().decode([String: Entry].self, from: data)
        else { return [:] }
        return savedEntries
    }

    private func persist(_ entries: [String: Entry]) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: key)
    }
}

@Observable
@MainActor
final class AppUninstallerViewModel {
    private struct ResidualScanRequest {
        let id: UUID
        let generation: UUID
        let task: Task<AppResidualFiles, Never>
    }

    typealias ResidualCacheEventObserver = @MainActor @Sendable (
        AppUninstallerResidualCacheEvent
    ) async -> Void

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
    private var residualTotalsByAppID: [UUID: Int64] = [:]
    private var residualCacheByAppID: [UUID: AppResidualFiles] = [:]
    var selectedResidualPaths: Set<String> = []
    var searchText = ""
    var report: UninstallReport?
    private(set) var residualPrefetchCompleted = 0
    private(set) var residualPrefetchTotal = 0

    private let service: any AppUninstalling
    private let residualTotalStore: AppUninstallerResidualTotalStore
    private let residualCacheEventObserver: ResidualCacheEventObserver?
    private var loadAppsTask: Task<Void, Never>?
    private var residualsTask: Task<Void, Never>?
    private var residualPrefetchTask: Task<Void, Never>?
    private var residualScanTasksByAppID: [UUID: ResidualScanRequest] = [:]
    private var residualCacheGeneration = UUID()
    private var residualPrefetchGeneration = UUID()
    private let residualPrefetchConcurrency = 2

    init(
        service: any AppUninstalling = AppUninstallerService(),
        residualTotalDefaults: UserDefaults = .standard,
        residualCacheEventObserver: ResidualCacheEventObserver? = nil
    ) {
        self.service = service
        self.residualTotalStore = AppUninstallerResidualTotalStore(defaults: residualTotalDefaults)
        self.residualCacheEventObserver = residualCacheEventObserver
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
        stopBackgroundResidualPrefetch()
        residualTotalsByAppID = [:]
        residualCacheByAppID = [:]
        phase = .loadingApps
        loadAppsTask = Task {
            let result = await service.scanApplications()
            guard !Task.isCancelled else { return }
            apps = result
            phase = .ready
            loadAppsTask = nil
            for app in result {
                if let cachedTotal = residualTotalStore.cachedResidualTotal(for: app) {
                    residualTotalsByAppID[app.id] = cachedTotal
                }
            }
            startBackgroundResidualPrefetch(for: result.filter {
                residualTotalsByAppID[$0.id] == nil
            })
        }
    }

    /// 仅在卸载器页面可见时补全各应用的关联文件总计。
    /// 最多两个应用同时扫描；底层 service 的 `findResiduals` 只查询完整快照。
    func stopBackgroundResidualPrefetch() {
        residualPrefetchGeneration = UUID()
        residualPrefetchTask?.cancel()
        residualPrefetchTask = nil
        residualPrefetchCompleted = 0
        residualPrefetchTotal = 0
    }

    func selectApp(_ app: InstalledApp) {
        beginSelection(app)
        if let cached = residualCacheByAppID[app.id] {
            applyResiduals(cached, for: app)
            return
        }
        residualsTask = Task { await loadResiduals(for: app) }
    }

    func selectAppForTesting(_ app: InstalledApp) async {
        beginSelection(app)
        if let cached = residualCacheByAppID[app.id] {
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
        if let cached = residualCacheByAppID[app.id] { return cached }

        let generation = residualCacheGeneration
        let request: ResidualScanRequest
        let created: Bool
        if let inFlight = residualScanTasksByAppID[app.id],
           inFlight.generation == generation {
            request = inFlight
            created = false
        } else {
            let service = service
            let scanTask = Task.detached(priority: .utility) {
                await service.findResiduals(for: app)
            }
            request = ResidualScanRequest(
                id: UUID(),
                generation: generation,
                task: scanTask
            )
            residualScanTasksByAppID[app.id] = request
            created = true
        }

        if let residualCacheEventObserver {
            await residualCacheEventObserver(.requestSelected(
                appID: app.id,
                generation: generation,
                requestID: request.id,
                created: created
            ))
        }

        let result = await request.task.value
        let canPublish = !Task.isCancelled
            && residualCacheGeneration == generation
            && residualScanTasksByAppID[app.id]?.id == request.id
        if canPublish {
            residualScanTasksByAppID.removeValue(forKey: app.id)
            residualCacheByAppID[app.id] = result
            residualTotalsByAppID[app.id] = result.totalSize
            residualTotalStore.save(residualTotal: result.totalSize, for: app)
        }

        if let residualCacheEventObserver {
            await residualCacheEventObserver(.requestCompleted(
                appID: app.id,
                generation: generation,
                requestID: request.id,
                published: canPublish
            ))
        }

        guard !Task.isCancelled,
              residualCacheGeneration == generation
        else {
            return AppResidualFiles(groups: [])
        }
        return residualCacheByAppID[app.id] ?? result
    }

    private func startBackgroundResidualPrefetch(for apps: [InstalledApp]) {
        guard !apps.isEmpty else { return }

        let generation = UUID()
        residualPrefetchGeneration = generation
        residualPrefetchCompleted = 0
        residualPrefetchTotal = apps.count
        residualPrefetchTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.runBackgroundResidualPrefetch(apps, generation: generation)
        }
    }

    private func runBackgroundResidualPrefetch(
        _ apps: [InstalledApp], generation: UUID
    ) async {
        await withTaskGroup(of: Void.self) { group in
            var pendingApps = ArraySlice(apps)

            func scheduleNextApp() {
                guard let app = pendingApps.popFirst() else { return }
                group.addTask { [weak self] in
                    guard let self else { return }
                    await self.prefetchResidualTotal(for: app, generation: generation)
                }
            }

            for _ in 0..<min(residualPrefetchConcurrency, pendingApps.count) {
                scheduleNextApp()
            }

            while await group.next() != nil {
                guard !Task.isCancelled,
                      residualPrefetchGeneration == generation
                else {
                    group.cancelAll()
                    break
                }
                scheduleNextApp()
            }
        }

        guard !Task.isCancelled,
              residualPrefetchGeneration == generation
        else { return }
        residualPrefetchTask = nil
    }

    private func prefetchResidualTotal(for app: InstalledApp, generation: UUID) async {
        guard !Task.isCancelled,
              residualPrefetchGeneration == generation
        else { return }

        _ = await cachedResiduals(for: app)

        guard !Task.isCancelled,
              residualPrefetchGeneration == generation
        else { return }
        residualPrefetchCompleted += 1
    }

    func selectAppFromURL(_ url: URL) {
        let path = url.path
        guard path.hasSuffix(".app"),
              let match = apps.first(where: { $0.path == path })
        else { return }
        selectApp(match)
    }

    func toggleResidual(_ item: ResidualItem) {
        guard item.canBulkSelect else { return }
        if selectedResidualPaths.contains(item.path) {
            selectedResidualPaths.remove(item.path)
        } else {
            selectedResidualPaths.insert(item.path)
        }
    }

    func canSelect(_ item: ResidualItem) -> Bool {
        item.canBulkSelect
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
        app.bundleSize + (residualTotalsByAppID[app.id] ?? 0)
    }

    func hasScannedResidualTotal(for app: InstalledApp) -> Bool {
        residualTotalsByAppID[app.id] != nil
    }

    var selectedResidualSize: Int64 {
        guard let residuals else { return 0 }
        return residuals.groups.flatMap(\.items)
            .filter { selectedResidualPaths.contains($0.path) }
            .reduce(0) { $0 + $1.size }
    }

    @discardableResult
    func uninstall() -> Task<Void, Never>? {
        guard let app = selectedApp, let residuals else { return nil }
        phase = .uninstalling

        let selected = residuals.groups.flatMap(\.items)
            .filter { selectedResidualPaths.contains($0.path) }
        let service = service
        return Task { [weak self] in
            let result = await service.uninstall(app: app, residualItems: selected)
            guard let self else { return }
            self.report = result
            guard result.appRemoved || result.residualsRemoved > 0 else {
                self.phase = .ready
                return
            }
            self.resetAfterMutation()
            self.loadApps()
        }
    }

    private func resetAfterMutation() {
        residualCacheGeneration = UUID()
        stopBackgroundResidualPrefetch()
        residualsTask?.cancel()
        residualsTask = nil
        residualScanTasksByAppID.values.forEach { $0.task.cancel() }
        residualScanTasksByAppID = [:]
        residualTotalsByAppID = [:]
        residualCacheByAppID = [:]
        residualTotalStore.removeAll()
        apps = []
        selectedApp = nil
        residuals = nil
        selectedResidualPaths = []
        loadAppsTask?.cancel()
        loadAppsTask = nil
        phase = .ready
    }

    func appIcon(for app: InstalledApp) -> NSImage {
        NSWorkspace.shared.icon(forFile: app.path)
    }
}
