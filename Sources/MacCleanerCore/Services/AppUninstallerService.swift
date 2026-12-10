import Foundation

public enum ApplicationScanEvent: Sendable {
    case discovered(InstalledApp)
    case appSizeUpdated(ApplicationCatalogKey, Int64)
    case associationProgress(completed: Int, total: Int)
}

public struct ApplicationScanSnapshot: Sendable {
    public let catalog: InstalledApplicationCatalog
    public let residuals: ResidualDiscoverySnapshot
    public let startedAt: Date
    public let completedAt: Date

    public init(
        catalog: InstalledApplicationCatalog,
        residuals: ResidualDiscoverySnapshot,
        startedAt: Date,
        completedAt: Date
    ) {
        self.catalog = catalog
        self.residuals = residuals
        self.startedAt = startedAt
        self.completedAt = completedAt
    }
}

public actor AppUninstallerService {
    public typealias ApplicationScanEventHandler = @Sendable (ApplicationScanEvent) -> Void

    enum RefreshStep: Sendable, Equatable {
        case catalogInvalidated
        case residualInvalidated
    }

    enum LifecycleEvent: Sendable, Equatable {
        case refreshStarted(UUID)
        case refreshCoalesced(UUID)
        case refreshCompleted(UUID)
        case scanWaitingForRefresh(UUID)
        case scanStarted
    }

    private actor EventRelay {
        private weak var service: AppUninstallerService?

        init(service: AppUninstallerService) {
            self.service = service
        }

        func publish(_ event: ApplicationScanEvent, buildID: UUID) async {
            guard let service else { return }
            await service.publish(event, buildID: buildID)
        }
    }

    private struct CompletedScan {
        let snapshot: ApplicationScanSnapshot
    }

    private struct BuildingScan {
        let id: UUID
        let epoch: UUID
        let task: Task<ApplicationScanSnapshot, Error>
        var listeners: [UUID: ApplicationScanEventHandler]
        var publishedEvents: [ApplicationScanEvent]
    }

    private struct RefreshBarrier {
        let id: UUID
        let task: Task<Void, Never>
    }

    private let catalogStore: ApplicationCatalogStore
    private let residualSnapshotStore: ResidualDiscoverySnapshotStore
    private let home: String
    private let configuredApplicationRoots: [String]
    private let identityProvider: any FileIdentityProviding
    private let executor: any SecureDeletionExecuting
    private let runningApplications: any RunningApplicationQuerying
    private let finishWaiterHook: (@Sendable (UUID) async -> Void)?
    private let refreshStepHook: (@Sendable (RefreshStep, UUID) async -> Void)?
    private let lifecycleObserver: (@Sendable (LifecycleEvent) -> Void)?
    private var epoch = UUID()
    /// 仅供当前 service 会话中的 `findResiduals` 做纯内存查询。
    /// 显式 `scanApplications` 必须重新进入 composite build，让两个底层 store
    /// 各自用 root / app / vendor signatures 判断是否可复用。
    private var latest: CompletedScan?
    private var building: BuildingScan?
    private var refreshBarrier: RefreshBarrier?

    public init(
        scanner: DiskScanner = DiskScanner(),
        identityProvider: any FileIdentityProviding = POSIXFileIdentityProvider(),
        homeDirectory: String = DiskScanner.homeDirectory,
        executor: any SecureDeletionExecuting = SecureDeletionExecutor(),
        runningApplications: any RunningApplicationQuerying = IdleRunningApplicationQuery()
    ) {
        _ = scanner // 旧参数仅保留源码兼容；扫描已迁移到会话级 stores。
        let applicationRoots = ApplicationCatalogStore.defaultRoots(homeDirectory: homeDirectory)
        let associationRoots = ApplicationAssociationRuleStore.defaultRootURLs(
            homeDirectory: homeDirectory
        )
        let ruleStore = ApplicationAssociationRuleStore(rootURLs: associationRoots)
        self.catalogStore = ApplicationCatalogStore(
            homeDirectory: homeDirectory,
            identityProvider: identityProvider
        )
        self.residualSnapshotStore = ResidualDiscoverySnapshotStore(
            builder: ResidualDiscoverySnapshotBuilder(
                rootURLs: associationRoots,
                ruleStore: ruleStore
            )
        )
        self.home = homeDirectory
        self.configuredApplicationRoots = applicationRoots.map(identityProvider.resolvedPath)
        self.identityProvider = identityProvider
        self.executor = executor
        self.runningApplications = runningApplications
        self.finishWaiterHook = nil
        self.refreshStepHook = nil
        self.lifecycleObserver = nil
    }

    /// 测试/package 内注入 seam。生产公开初始化器始终固定为系统级和当前用户级
    /// Applications 根，不能借此开放任意删除根。
    init(
        catalogStore: ApplicationCatalogStore,
        residualSnapshotStore: ResidualDiscoverySnapshotStore,
        configuredApplicationRoots: [String],
        identityProvider: any FileIdentityProviding,
        homeDirectory: String,
        finishWaiterHook: (@Sendable (UUID) async -> Void)? = nil,
        refreshStepHook: (@Sendable (RefreshStep, UUID) async -> Void)? = nil,
        lifecycleObserver: (@Sendable (LifecycleEvent) -> Void)? = nil,
        executor: any SecureDeletionExecuting = SecureDeletionExecutor(),
        runningApplications: any RunningApplicationQuerying = IdleRunningApplicationQuery()
    ) {
        self.catalogStore = catalogStore
        self.residualSnapshotStore = residualSnapshotStore
        self.home = homeDirectory
        self.configuredApplicationRoots = configuredApplicationRoots.map(
            identityProvider.resolvedPath
        )
        self.identityProvider = identityProvider
        self.executor = executor
        self.runningApplications = runningApplications
        self.finishWaiterHook = finishWaiterHook
        self.refreshStepHook = refreshStepHook
        self.lifecycleObserver = lifecycleObserver
    }

    deinit {
        building?.task.cancel()
        refreshBarrier?.task.cancel()
    }

    // MARK: - 删除策略

    private var appBundlePolicy: DeletionPolicy {
        DeletionPolicy(
            allowedRoots: configuredApplicationRoots,
            protectedExactPaths: ["/", home],
            protectedSubtrees: Self.protectedSubtrees
        )
    }

    private var residualPolicy: DeletionPolicy {
        DeletionPolicy(
            allowedRoots: [
                "\(home)/Library/Application Support",
                "\(home)/Library/Preferences",
                "\(home)/Library/Caches",
                "\(home)/Library/Logs",
                "\(home)/Library/LaunchAgents",
                "/Library/LaunchDaemons",
                "\(home)/Library/Saved Application State",
                "\(home)/Library/Containers",
                "\(home)/Library/Group Containers",
                "\(home)/Library/Application Scripts",
                "\(home)/Library/HTTPStorages",
                "\(home)/Library/WebKit",
                "\(home)/Library/Logs/DiagnosticReports",
                "/Library/Logs/DiagnosticReports",
            ],
            protectedExactPaths: ["/", home],
            protectedSubtrees: Self.protectedSubtrees
        )
    }

    private static let protectedSubtrees = [
        "/System", "/usr/bin", "/usr/lib", "/usr/sbin", "/usr/share",
        "/bin", "/sbin", "/private/var/db",
    ]

    private func makeGuard(for policy: DeletionPolicy) -> DeletionGuard {
        DeletionGuard(
            allowedRoots: policy.allowedRoots,
            identityProvider: identityProvider,
            protectedExactPaths: policy.protectedExactPaths,
            protectedSubtrees: policy.protectedSubtrees
        )
    }

    // MARK: - 一次完整 Applications 扫描

    public func scanApplications(
        onEvent: ApplicationScanEventHandler?
    ) async -> ApplicationScanSnapshot {
        guard await waitForRefreshBarrierIfNeeded() else {
            return Self.emptySnapshot()
        }
        lifecycleObserver?(.scanStarted)
        let listenerID = UUID()

        let task: Task<ApplicationScanSnapshot, Error>
        let buildID: UUID
        let scanEpoch: UUID
        if var building {
            if let onEvent {
                building.listeners[listenerID] = onEvent
                building.publishedEvents.forEach(onEvent)
            }
            self.building = building
            task = building.task
            buildID = building.id
            scanEpoch = building.epoch
        } else {
            let id = UUID()
            let currentEpoch = epoch
            let catalogStore = self.catalogStore
            let residualSnapshotStore = self.residualSnapshotStore
            let relay = EventRelay(service: self)
            let task = Task.detached {
                let startedAt = Date()
                let discovery = AsyncStream.makeStream(of: InstalledApp.self)
                let discoveryConsumer = Task {
                    for await application in discovery.stream {
                        await relay.publish(.discovered(application), buildID: id)
                    }
                }
                let catalog: InstalledApplicationCatalog
                do {
                    catalog = try await catalogStore.catalog { application in
                        discovery.continuation.yield(application)
                    }
                } catch {
                    discovery.continuation.finish()
                    await discoveryConsumer.value
                    throw error
                }
                discovery.continuation.finish()
                await discoveryConsumer.value
                try Task.checkCancellation()

                let total = catalog.applications.count
                await relay.publish(
                    .associationProgress(completed: 0, total: total),
                    buildID: id
                )
                let residuals = try await residualSnapshotStore.snapshot(for: catalog)
                try Task.checkCancellation()
                guard residuals.catalogGeneration == catalog.generation else {
                    throw CancellationError()
                }
                if total > 0 {
                    await relay.publish(
                        .associationProgress(completed: total, total: total),
                        buildID: id
                    )
                }
                return ApplicationScanSnapshot(
                    catalog: catalog,
                    residuals: residuals,
                    startedAt: startedAt,
                    completedAt: Date()
                )
            }
            latest = nil
            self.building = BuildingScan(
                id: id,
                epoch: currentEpoch,
                task: task,
                listeners: onEvent.map { [listenerID: $0] } ?? [:],
                publishedEvents: []
            )
            buildID = id
            scanEpoch = currentEpoch
            return await finishOrEmpty(
                task: task,
                buildID: buildID,
                epoch: scanEpoch,
                listenerID: listenerID
            )
        }

        return await finishOrEmpty(
            task: task,
            buildID: buildID,
            epoch: scanEpoch,
            listenerID: listenerID
        )
    }

    /// 兼容旧调用点；真正的扫描仍是一次 catalog + residual composite build。
    public func scanApplications() async -> [InstalledApp] {
        await scanApplications(onEvent: nil).catalog.applications
    }

    /// 有完整快照时只做字典查询；无快照时触发一次完整 Applications 扫描。
    /// 不再执行任何逐应用 Preferences/Launch/Group/Crash/vendor 枚举。
    public func findResiduals(for app: InstalledApp) async -> AppResidualFiles {
        if let latest {
            return latest.snapshot.residuals.residuals(for: app.catalogKey)
        }
        let snapshot = await scanApplications(onEvent: nil)
        return snapshot.residuals.residuals(for: app.catalogKey)
    }

    public func refreshApplications() async {
        if let refreshBarrier {
            lifecycleObserver?(.refreshCoalesced(refreshBarrier.id))
            await refreshBarrier.task.value
            finishRefreshBarrierIfCurrent(refreshBarrier.id)
            return
        }

        epoch = UUID()
        building?.task.cancel()
        building = nil
        latest = nil
        let refreshID = UUID()
        let catalogStore = catalogStore
        let residualSnapshotStore = residualSnapshotStore
        let refreshStepHook = refreshStepHook
        lifecycleObserver?(.refreshStarted(refreshID))
        let task = Task {
            await catalogStore.refresh()
            await refreshStepHook?(.catalogInvalidated, refreshID)
            await residualSnapshotStore.refresh()
            await refreshStepHook?(.residualInvalidated, refreshID)
        }
        refreshBarrier = RefreshBarrier(id: refreshID, task: task)
        await task.value
        finishRefreshBarrierIfCurrent(refreshID)
    }

    private func waitForRefreshBarrierIfNeeded() async -> Bool {
        while let refreshBarrier {
            lifecycleObserver?(.scanWaitingForRefresh(refreshBarrier.id))
            await refreshBarrier.task.value
            finishRefreshBarrierIfCurrent(refreshBarrier.id)
            if Task.isCancelled { return false }
        }
        return true
    }

    private func finishRefreshBarrierIfCurrent(_ refreshID: UUID) {
        guard refreshBarrier?.id == refreshID else { return }
        refreshBarrier = nil
        lifecycleObserver?(.refreshCompleted(refreshID))
    }

    private func finishOrEmpty(
        task: Task<ApplicationScanSnapshot, Error>,
        buildID: UUID,
        epoch scanEpoch: UUID,
        listenerID: UUID
    ) async -> ApplicationScanSnapshot {
        do {
            return try await finish(
                task: task,
                buildID: buildID,
                epoch: scanEpoch,
                listenerID: listenerID
            )
        } catch {
            return Self.emptySnapshot()
        }
    }

    private func finish(
        task: Task<ApplicationScanSnapshot, Error>,
        buildID: UUID,
        epoch scanEpoch: UUID,
        listenerID: UUID
    ) async throws -> ApplicationScanSnapshot {
        defer { removeListener(listenerID, buildID: buildID) }
        do {
            let snapshot = try await Self.waitForSharedBuild(task)
            if let finishWaiterHook {
                await finishWaiterHook(buildID)
            }
            try Task.checkCancellation()
            guard epoch == scanEpoch else { throw CancellationError() }
            let isCurrentBuild = building?.id == buildID
            if isCurrentBuild {
                latest = CompletedScan(
                    snapshot: snapshot
                )
                building = nil
            }
            return snapshot
        } catch {
            if !Task.isCancelled, building?.id == buildID {
                building = nil
            }
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    private func publish(_ event: ApplicationScanEvent, buildID: UUID) {
        guard var building, building.id == buildID else { return }
        building.publishedEvents.append(event)
        let listeners = Array(building.listeners.values)
        self.building = building
        listeners.forEach { $0(event) }
    }

    private func removeListener(_ listenerID: UUID, buildID: UUID) {
        guard var building, building.id == buildID else { return }
        building.listeners.removeValue(forKey: listenerID)
        self.building = building
    }

    private nonisolated static func waitForSharedBuild(
        _ task: Task<ApplicationScanSnapshot, Error>
    ) async throws -> ApplicationScanSnapshot {
        let waiter = ApplicationScanBuildWaiter<ApplicationScanSnapshot>()
        return try await withTaskCancellationHandler {
            try await waiter.value(of: task)
        } onCancel: {
            waiter.cancel()
        }
    }

    private nonisolated static func emptySnapshot() -> ApplicationScanSnapshot {
        let generation = UUID()
        let catalog = InstalledApplicationCatalog(
            generation: generation,
            applications: []
        )
        let residuals = ResidualDiscoverySnapshot(
            residualsByApplicationKey: [:],
            rootSignatures: [:],
            catalogGeneration: generation,
            scannedAt: Date(),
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
        let now = Date()
        return ApplicationScanSnapshot(
            catalog: catalog,
            residuals: residuals,
            startedAt: now,
            completedAt: now
        )
    }

    // MARK: - 卸载

    public func uninstall(
        app: InstalledApp,
        residualItems: [ResidualItem],
        mode: UninstallMode = .application
    ) async -> UninstallReport {
        if runningApplications.isRunning(bundlePath: app.path) {
            return UninstallReport(
                appName: app.name,
                appRemoved: false,
                residualsRemoved: 0,
                appFailure: FailedItem(
                    path: app.path,
                    error: "应用正在运行，请先退出",
                    reason: .fileInUse,
                    expectedSize: app.bundleSize
                ),
                residualFailures: skippedResiduals(residualItems),
                bytesMovedToTrash: 0
            )
        }
        let report = makeUninstallReport(app: app, residualItems: residualItems, mode: mode)
        if report.appRemoved || report.residualsRemoved > 0 {
            await refreshApplications()
        }
        return report
    }

    private func makeUninstallReport(
        app: InstalledApp,
        residualItems: [ResidualItem],
        mode: UninstallMode
    ) -> UninstallReport {
        switch mode {
        case .residualsOnly:
            let outcome = deleteResiduals(of: app, items: residualItems)
            return UninstallReport(
                appName: app.name,
                appRemoved: false,
                residualsRemoved: outcome.removed,
                appFailure: nil,
                residualFailures: outcome.failures,
                bytesMovedToTrash: outcome.bytes
            )
        case .application:
            let appOutcome = removeApplication(app)
            guard appOutcome.removed else {
                return UninstallReport(
                    appName: app.name,
                    appRemoved: false,
                    residualsRemoved: 0,
                    appFailure: appOutcome.failure,
                    residualFailures: skippedResiduals(residualItems),
                    bytesMovedToTrash: 0
                )
            }
            let outcome = deleteResiduals(of: app, items: residualItems)
            return UninstallReport(
                appName: app.name,
                appRemoved: true,
                residualsRemoved: outcome.removed,
                appFailure: nil,
                residualFailures: outcome.failures,
                bytesMovedToTrash: appOutcome.bytes + outcome.bytes
            )
        }
    }

    private func removeApplication(
        _ app: InstalledApp
    ) -> (removed: Bool, bytes: Int64, failure: FailedItem?) {
        guard app.fileIdentity != nil else {
            return (false, 0, identityUnavailableFailure(path: app.path, expectedSize: app.bundleSize))
        }
        let appGuard = makeGuard(for: appBundlePolicy)
        do {
            let validated = try appGuard.validatedTarget(
                path: app.path,
                expectedIdentity: app.fileIdentity
            )
            guard isAllowedApplicationBundle(
                validatedPath: validated.canonicalPath,
                catalogKey: app.catalogKey
            ) else {
                return (false, 0, unsafeTargetFailure(
                    path: app.path,
                    expectedSize: app.bundleSize,
                    message: "应用包路径结构或 catalog key 不匹配"
                ))
            }
            switch executor.execute(
                target: validated,
                expectedSize: app.bundleSize,
                expectedFingerprint: nil,
                mode: .trash
            ) {
            case .cleaned(let cleanedItem):
                return (true, verifiedTrashBytes(cleanedItem), nil)
            case .failed(let failedItem):
                return (false, 0, failedItem)
            }
        } catch {
            return (false, 0, failedItem(
                path: app.path,
                expectedSize: app.bundleSize,
                error: error
            ))
        }
    }

    private func deleteResiduals(
        of app: InstalledApp,
        items: [ResidualItem]
    ) -> (removed: Int, failures: [FailedItem], bytes: Int64) {
        let residualGuard = makeGuard(for: residualPolicy)
        var removed = 0
        var failures: [FailedItem] = []
        var bytes: Int64 = 0
        for item in items {
            let result = deleteResidual(item, of: app, using: residualGuard)
            switch result {
            case .cleaned(let cleanedItem):
                removed += 1
                bytes += verifiedTrashBytes(cleanedItem)
            case .failed(let failedItem):
                failures.append(failedItem)
            }
        }
        return (removed, failures, bytes)
    }

    private func deleteResidual(
        _ item: ResidualItem,
        of app: InstalledApp,
        using residualGuard: DeletionGuard
    ) -> SecureDeletionResult {
        guard item.canSelectIndividually else {
            return .failed(identityUnavailableFailure(path: item.path, expectedSize: item.size))
        }
        guard item.associatedApplicationKeys.contains(app.catalogKey) else {
            return .failed(unsafeTargetFailure(
                path: item.path,
                expectedSize: item.size,
                message: "残留项与目标应用无明确关联"
            ))
        }
        do {
            let validated = try residualGuard.validatedTarget(
                path: item.path,
                expectedIdentity: item.fileIdentity
            )
            return executor.execute(
                target: validated,
                expectedSize: item.size,
                expectedFingerprint: nil,
                mode: .trash
            )
        } catch {
            return .failed(failedItem(path: item.path, expectedSize: item.size, error: error))
        }
    }

    private func skippedResiduals(_ items: [ResidualItem]) -> [FailedItem] {
        items.map { item in
            FailedItem(
                path: item.path,
                error: "应用本体未移除，已跳过",
                reason: .appNotRemoved,
                expectedSize: item.size
            )
        }
    }

    private func verifiedTrashBytes(_ item: CleanedItem) -> Int64 {
        item.verified && item.movedToTrash ? item.expectedSize : 0
    }

    private func identityUnavailableFailure(path: String, expectedSize: Int64) -> FailedItem {
        FailedItem(
            path: path,
            error: "无法确认文件身份",
            reason: .identityUnavailable,
            expectedSize: expectedSize
        )
    }

    private func unsafeTargetFailure(
        path: String,
        expectedSize: Int64,
        message: String
    ) -> FailedItem {
        FailedItem(
            path: path,
            error: message,
            reason: .unsafeTarget,
            expectedSize: expectedSize
        )
    }

    private func failedItem(path: String, expectedSize: Int64, error: Error) -> FailedItem {
        if let guardError = error as? DeletionGuardError {
            return FailedItem(
                path: path,
                error: describe(guardError),
                reason: reason(for: guardError),
                expectedSize: expectedSize
            )
        }
        return FailedItem(
            path: path,
            error: "无法确认文件身份",
            reason: .identityUnavailable,
            expectedSize: expectedSize
        )
    }

    private func reason(for error: DeletionGuardError) -> FailureReason {
        switch error {
        case .targetMissing:
            return .notFound
        case .invalidFinalComponent, .outsideAllowedRoots, .protectedRoot,
             .protectedSubtree, .symbolicLink:
            return .unsafeTarget
        case .identityChanged:
            return .identityChanged
        case .identityUnavailable:
            return .identityUnavailable
        }
    }

    private func describe(_ error: DeletionGuardError) -> String {
        switch error {
        case .invalidFinalComponent:
            return "目标路径的最终组件不安全"
        case .targetMissing:
            return "目标不存在或无法访问"
        case .outsideAllowedRoots:
            return "目标超出允许的删除范围"
        case .protectedRoot:
            return "目标是受保护的系统或用户路径"
        case .protectedSubtree:
            return "目标位于受保护的系统目录内"
        case .symbolicLink:
            return "目标是符号链接，已拒绝执行"
        case .identityChanged:
            return "文件在扫描后已被替换或移动"
        case .identityUnavailable:
            return "无法确认文件身份"
        }
    }

    private func isAllowedApplicationBundle(
        validatedPath: String,
        catalogKey: ApplicationCatalogKey
    ) -> Bool {
        guard (validatedPath as NSString).pathExtension
            .caseInsensitiveCompare("app") == .orderedSame else { return false }

        let catalogPath = identityProvider.resolvedPath(catalogKey.canonicalPath)
        guard catalogPath == validatedPath else { return false }

        for root in configuredApplicationRoots {
            guard TraversalRootPlanner.contains(root, path: validatedPath),
                  validatedPath != root else { continue }
            let relative = String(validatedPath.dropFirst(root.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let components = (relative as NSString).pathComponents
            if components.count == 1 { return true }
            if components.count == 2,
               (components[0] as NSString).pathExtension
                   .caseInsensitiveCompare("app") != .orderedSame {
                return true
            }
        }
        return false
    }

    /// 旧测试与外部调用的名称解析兼容入口；catalog store 使用同一优先级。
    static func resolvedName(plist: [String: Any], bundle: Bundle?, path: String) -> String {
        let localized = bundle?.localizedInfoDictionary
        return localized?["CFBundleDisplayName"] as? String
            ?? plist["CFBundleDisplayName"] as? String
            ?? localized?["CFBundleName"] as? String
            ?? plist["CFBundleName"] as? String
            ?? ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    }
}

public protocol AppUninstalling: Sendable {
    func scanApplications(
        onEvent: (@Sendable (ApplicationScanEvent) -> Void)?
    ) async -> ApplicationScanSnapshot
    func refreshApplications() async
    func findResiduals(for app: InstalledApp) async -> AppResidualFiles
    func uninstall(
        app: InstalledApp,
        residualItems: [ResidualItem],
        mode: UninstallMode
    ) async -> UninstallReport
}

public extension AppUninstalling {
    func uninstall(
        app: InstalledApp,
        residualItems: [ResidualItem]
    ) async -> UninstallReport {
        await uninstall(app: app, residualItems: residualItems, mode: .application)
    }

    func scanApplications() async -> [InstalledApp] {
        await scanApplications(onEvent: nil).catalog.applications
    }
}

extension AppUninstallerService: AppUninstalling {}
