import AppKit
import Foundation
import MacCleanerCore

enum AppUninstallerScanStateEvent: Sendable, Equatable {
    case discovered(ApplicationCatalogKey)
    case associationProgress(completed: Int, total: Int)
    case completed(UUID)
    case staleCompletionRejected(UUID)
}

@Observable
@MainActor
final class AppUninstallerViewModel {
    typealias ScanStateObserver = @MainActor @Sendable (
        AppUninstallerScanStateEvent
    ) async -> Void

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
    var report: UninstallReport?
    private(set) var applicationSnapshot: ApplicationScanSnapshot?
    private(set) var associationProgressCompleted = 0
    private(set) var associationProgressTotal = 0

    private let service: any AppUninstalling
    private let scanStateObserver: ScanStateObserver?
    private var loadAppsTask: Task<Void, Never>?
    private var loadAppsRequestID: UUID?
    private var sessionGeneration = UUID()
    private var uninstallTask: Task<Void, Never>?
    private var uninstallRequestID: UUID?

    init(
        service: any AppUninstalling = AppUninstallerService(),
        scanStateObserver: ScanStateObserver? = nil
    ) {
        self.service = service
        self.scanStateObserver = scanStateObserver
    }

    var filteredApps: [InstalledApp] {
        let query = Self.normalizedSearchText(searchText)
        guard !query.isEmpty else { return apps }
        return apps.filter { app in
            [app.name, app.bundleID, app.executableName ?? ""]
                .contains { Self.normalizedSearchText($0).contains(query) }
        }
    }

    var associationProgressText: String? {
        guard phase == .loadingApps, !apps.isEmpty else { return nil }
        if associationProgressTotal > 0 {
            return "正在扫描应用关联资源 \(associationProgressCompleted)/\(associationProgressTotal)"
        }
        return "正在扫描应用关联资源"
    }

    func loadApps() {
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

    /// 显式刷新会废弃旧 generation，再开始一次新的 composite scan。
    func refreshApps() {
        invalidateSession(clearReport: true)
        loadApps()
    }

    /// 页面离开时仅取消仍在途的 VM 扫描；已完成的会话快照继续保留。
    func cancelInFlightScan() {
        guard loadAppsTask != nil else { return }
        sessionGeneration = UUID()
        loadAppsRequestID = nil
        loadAppsTask?.cancel()
        loadAppsTask = nil
        associationProgressCompleted = 0
        associationProgressTotal = 0
        phase = apps.isEmpty ? .idle : .ready
    }

    func selectApp(_ app: InstalledApp) {
        let selected = applicationSnapshot?.catalog.byKey[app.catalogKey]
            ?? apps.first(where: { $0.catalogKey == app.catalogKey })
            ?? app
        selectedApp = selected
        selectedResidualPaths = []
        report = nil
        if let applicationSnapshot {
            residuals = applicationSnapshot.residuals.residuals(for: selected.catalogKey)
            phase = .ready
        } else {
            residuals = nil
            phase = loadAppsTask == nil ? .ready : .loadingApps
        }
    }

    func selectAppForTesting(_ app: InstalledApp) async {
        selectApp(app)
    }

    func selectAppFromURL(_ url: URL) {
        let path = url.standardizedFileURL.path
        guard (path as NSString).pathExtension.caseInsensitiveCompare("app") == .orderedSame,
              let match = apps.first(where: {
                  URL(fileURLWithPath: $0.path).standardizedFileURL.path == path
              })
        else { return }
        selectApp(match)
    }

    func toggleResidual(_ item: ResidualItem) {
        guard item.canSelectIndividually else { return }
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

    var hasSelectableResiduals: Bool {
        !bulkSelectableResidualPaths.isEmpty
    }

    var areAllSelectableResidualsSelected: Bool {
        let selectablePaths = bulkSelectableResidualPaths
        return !selectablePaths.isEmpty && selectablePaths.isSubset(of: selectedResidualPaths)
    }

    func toggleSelectAllResiduals() {
        let selectablePaths = bulkSelectableResidualPaths
        guard !selectablePaths.isEmpty else { return }
        if selectablePaths.isSubset(of: selectedResidualPaths) {
            selectedResidualPaths.subtract(selectablePaths)
        } else {
            selectedResidualPaths.formUnion(selectablePaths)
        }
    }

    func displaySize(for app: InstalledApp) -> Int64 {
        app.bundleSize
            + (applicationSnapshot?.residuals.residuals(for: app.catalogKey).totalSize ?? 0)
    }

    func hasScannedResidualTotal(for app: InstalledApp) -> Bool {
        applicationSnapshot?.catalog.byKey[app.catalogKey] != nil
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
        let requestID = UUID()
        uninstallRequestID = requestID
        phase = .uninstalling
        let service = service

        let task = Task { [weak self] in
            let result = await service.uninstall(app: app, residualItems: selected)
            guard let self, self.uninstallRequestID == requestID else { return }
            self.uninstallRequestID = nil
            self.uninstallTask = nil
            self.report = result
            guard result.appRemoved || result.residualsRemoved > 0 else {
                self.phase = .ready
                return
            }
            self.invalidateSession(clearReport: false)
            self.loadApps()
        }
        uninstallTask = task
        return task
    }

    func appIcon(for app: InstalledApp) -> NSImage {
        NSWorkspace.shared.icon(forFile: app.path)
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

        let selectedKey = selectedApp?.catalogKey
        applicationSnapshot = snapshot
        apps = snapshot.catalog.applications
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
        loadAppsRequestID = nil
        loadAppsTask?.cancel()
        loadAppsTask = nil
        applicationSnapshot = nil
        apps = []
        selectedApp = nil
        residuals = nil
        selectedResidualPaths = []
        associationProgressCompleted = 0
        associationProgressTotal = 0
        if clearReport { report = nil }
        phase = .idle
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
