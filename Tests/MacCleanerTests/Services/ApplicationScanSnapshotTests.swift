import Foundation
import Testing
@testable import MacCleanerCore

@Suite(.serialized)
struct ApplicationScanSnapshotTests {
    @Test("生产 service 在慢 fallback 校准完成前流式发布已完成应用")
    func serviceStreamsFastApplicationBeforeSlowCalibrationCompletes() async throws {
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("application-streaming-\(UUID().uuidString)", isDirectory: true)
        let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
        let home = temporary.appendingPathComponent("Home", isDirectory: true)
        try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try createApplicationScanFixtureApp(
            name: "Fast",
            bundleID: "com.example.fast",
            root: applications
        )
        try createApplicationScanFixtureApp(
            name: "Slow",
            bundleID: "com.example.slow",
            root: applications
        )

        let traversalGate = ApplicationScanAsyncTraversalGate()
        let sizeProvider = SelectiveApplicationScanSizeProvider(
            sizesByName: ["Fast.app": 1_024]
        )
        let catalogStore = ApplicationCatalogStore(
            roots: [applications.path],
            sizeProvider: sizeProvider,
            traversalBuilder: GatedApplicationScanTraversalBuilder(gate: traversalGate),
            identityProvider: POSIXFileIdentityProvider()
        )
        let roots = ApplicationAssociationRuleStore.defaultRootURLs(homeDirectory: home.path)
        let service = AppUninstallerService(
            catalogStore: catalogStore,
            residualSnapshotStore: ResidualDiscoverySnapshotStore(
                builder: ResidualDiscoverySnapshotBuilder(
                    rootURLs: roots,
                    fileSystem: ApplicationScanResidualFileSystem(),
                    ruleStore: ApplicationAssociationRuleStore(
                        data: Data(#"{"version":1,"applications":[]}"#.utf8),
                        rootURLs: roots
                    ),
                    measurementProvider: EmptyApplicationScanMeasurementProvider()
                )
            ),
            configuredApplicationRoots: [applications.path],
            identityProvider: POSIXFileIdentityProvider(),
            homeDirectory: home.path
        )
        let events = LockedApplicationScanEvents()
        let scan = Task {
            await service.scanApplications { events.append($0) }
        }

        await traversalGate.waitUntilStarted()

        #expect(events.values == [.discovered("Fast", 1_024)])
        await traversalGate.release()
        let snapshot = await scan.value
        #expect(snapshot.catalog.applications.map(\.name) == ["Fast", "Slow"])
    }

    @Test("协议级显式刷新在父目录 mtime 不变时仍重建 generation 和大小")
    func protocolRefreshInvalidatesRealStoresWithoutParentMTimeChange() async throws {
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("application-explicit-refresh-\(UUID().uuidString)", isDirectory: true)
        let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
        let home = temporary.appendingPathComponent("Home", isDirectory: true)
        try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let appURL = try createApplicationScanFixtureApp(
            name: "Mutable",
            bundleID: "com.example.mutable",
            root: applications
        )
        let payload = appURL.appendingPathComponent("Contents/Payload")
        try Data(repeating: 0x1, count: 32).write(to: payload)
        let rootDate = try #require(
            FileManager.default.attributesOfItem(atPath: applications.path)[.modificationDate] as? Date
        )
        let catalogStore = ApplicationCatalogStore(
            roots: [applications.path],
            sizeProvider: PayloadApplicationScanSizeProvider(),
            traversalBuilder: EmptyApplicationScanTraversalBuilder(),
            identityProvider: POSIXFileIdentityProvider()
        )
        let roots = ApplicationAssociationRuleStore.defaultRootURLs(homeDirectory: home.path)
        let concrete = AppUninstallerService(
            catalogStore: catalogStore,
            residualSnapshotStore: ResidualDiscoverySnapshotStore(
                builder: ResidualDiscoverySnapshotBuilder(
                    rootURLs: roots,
                    fileSystem: ApplicationScanResidualFileSystem(),
                    ruleStore: ApplicationAssociationRuleStore(
                        data: Data(#"{"version":1,"applications":[]}"#.utf8),
                        rootURLs: roots
                    ),
                    measurementProvider: EmptyApplicationScanMeasurementProvider()
                )
            ),
            configuredApplicationRoots: [applications.path],
            identityProvider: POSIXFileIdentityProvider(),
            homeDirectory: home.path
        )
        let service: any AppUninstalling = concrete

        let first = await service.scanApplications(onEvent: nil)
        try Data(repeating: 0x2, count: 96).write(to: payload)
        try FileManager.default.setAttributes(
            [.modificationDate: rootDate],
            ofItemAtPath: applications.path
        )

        await service.refreshApplications()
        let second = await service.scanApplications(onEvent: nil)

        #expect(first.catalog.generation != second.catalog.generation)
        #expect(first.catalog.applications.first?.bundleSize == 32)
        #expect(second.catalog.applications.first?.bundleSize == 96)
    }

    @Test("并发完整扫描只构建一个 generation，晚订阅者收到确定性重放")
    func concurrentScansShareBuildAndReplayEvents() async throws {
        try await withApplicationScanFixture(applicationCount: 3, gatedResidualBuild: true) { fixture in
            let firstEvents = LockedApplicationScanEvents()
            let secondEvents = LockedApplicationScanEvents()

            let first = Task {
                await fixture.service.scanApplications { firstEvents.append($0) }
            }
            await fixture.buildGate.waitUntilStarted()

            let second = Task {
                await fixture.service.scanApplications { secondEvents.append($0) }
            }
            fixture.buildGate.release()

            let firstSnapshot = await first.value
            let secondSnapshot = await second.value

            #expect(firstSnapshot.catalog.generation == secondSnapshot.catalog.generation)
            #expect(firstSnapshot.residuals.catalogGeneration == firstSnapshot.catalog.generation)
            #expect(fixture.sizeProvider.callCount == 3)
            #expect(fixture.residualBuildCounter.value == 1)
            #expect(firstEvents.values == secondEvents.values)
            #expect(firstEvents.values == [
                .discovered("App-000", 1_024),
                .discovered("App-001", 1_024),
                .discovered("App-002", 1_024),
                .progress(0, 3),
                .progress(3, 3),
            ])
            #expect(!firstEvents.values.contains { event in
                if case .sizeUpdated = event { return true }
                return false
            }, "catalog 已提供最终大小时不能伪造 appSizeUpdated")
        }
    }

    @Test("同 epoch 的共享 waiter 在下一次显式扫描后仍返回原快照")
    func completedSharedWaiterSurvivesNextExplicitScan() async throws {
        let finishGate = ApplicationScanFinishGate()
        try await withApplicationScanFixture(
            applicationCount: 1,
            gatedResidualBuild: true,
            finishWaiterHook: { buildID in
                await finishGate.wait(buildID: buildID)
            }
        ) { fixture in
            let completions = ApplicationScanCompletionQueue()
            let first = Task {
                let snapshot = await fixture.service.scanApplications(onEvent: nil)
                await completions.append(snapshot)
                return snapshot
            }
            await fixture.buildGate.waitUntilStarted()
            let second = Task {
                let snapshot = await fixture.service.scanApplications(onEvent: nil)
                await completions.append(snapshot)
                return snapshot
            }

            fixture.buildGate.release()
            await finishGate.waitUntilArrivalCount(2)
            await finishGate.releaseOne()
            let committedA = await completions.next()
            #expect(committedA.catalog.applications.count == 1)

            try createApplicationScanFixtureApp(
                name: "Added-For-B",
                bundleID: "com.example.added-for-b",
                root: fixture.applicationsRoot
            )
            let snapshotB = await fixture.service.scanApplications(onEvent: nil)
            #expect(snapshotB.catalog.applications.count == 2)

            await finishGate.releaseAll()
            let firstA = await first.value
            let secondA = await second.value

            #expect(firstA.catalog.applications.count == 1)
            #expect(secondA.catalog.applications.count == 1)
            #expect(firstA.catalog.generation == secondA.catalog.generation)
            #expect(snapshotB.catalog.generation != firstA.catalog.generation)
            #expect(fixture.sizeProvider.callCount == 3)
            #expect(fixture.residualBuildCounter.value == 2)
        }
    }

    @Test("refresh 使已成功但尚未收尾的 waiter 返回 stale 空快照")
    func refreshRejectsSuccessfulWaiterBeforeCommit() async throws {
        let finishGate = ApplicationScanFinishGate()
        try await withApplicationScanFixture(
            applicationCount: 1,
            finishWaiterHook: { buildID in
                await finishGate.wait(buildID: buildID)
            }
        ) { fixture in
            let stale = Task {
                await fixture.service.scanApplications(onEvent: nil)
            }
            await finishGate.waitUntilArrivalCount(1)

            await fixture.service.refreshApplications()
            await finishGate.releaseAll()
            let staleSnapshot = await stale.value
            let currentSnapshot = await fixture.service.scanApplications(onEvent: nil)

            #expect(staleSnapshot.catalog.applications.isEmpty)
            #expect(currentSnapshot.catalog.applications.count == 1)
            #expect(fixture.sizeProvider.callCount == 2)
            #expect(fixture.residualBuildCounter.value == 2)
        }
    }

    @Test("取消一个完整扫描 waiter 不会取消共享 build")
    func cancellingOneWaiterKeepsSharedBuildAlive() async throws {
        try await withApplicationScanFixture(applicationCount: 1, gatedResidualBuild: true) { fixture in
            let cancelledCompletion = ApplicationScanCompletionFlag()
            let cancelled = Task {
                _ = await fixture.service.scanApplications(onEvent: nil)
                await cancelledCompletion.markCompleted()
            }
            await fixture.buildGate.waitUntilStarted()

            let survivor = Task {
                await fixture.service.scanApplications(onEvent: nil)
            }
            cancelled.cancel()

            let cancelledPromptly = await waitForApplicationScanCompletion(cancelledCompletion)
            fixture.buildGate.release()
            _ = await cancelled.value
            let survivingSnapshot = await survivor.value

            #expect(cancelledPromptly, "取消 caller 应立即退出，不能等待共享磁盘扫描完成")
            #expect(survivingSnapshot.catalog.applications.count == 1)
            #expect(fixture.residualBuildCounter.value == 1)
        }
    }

    @Test("完整扫描后 200 个应用查询残留不再访问文件系统")
    func residualLookupForTwoHundredAppsIsPureMemory() async throws {
        try await withApplicationScanFixture(applicationCount: 200) { fixture in
            let snapshot = await fixture.service.scanApplications(onEvent: nil)
            let ioAfterScan = fixture.fileSystem.totalIOCount
            let buildCountAfterScan = fixture.residualBuildCounter.value

            for app in snapshot.catalog.applications {
                _ = await fixture.service.findResiduals(for: app)
            }

            #expect(snapshot.catalog.applications.count == 200)
            #expect(fixture.fileSystem.totalIOCount == ioAfterScan)
            #expect(fixture.residualBuildCounter.value == buildCountAfterScan)
        }
    }

    @Test("显式刷新使 catalog 与 residual composite 进入新 generation")
    func refreshStartsANewGeneration() async throws {
        try await withApplicationScanFixture(applicationCount: 2) { fixture in
            let first = await fixture.service.scanApplications(onEvent: nil)

            await fixture.service.refreshApplications()
            let second = await fixture.service.scanApplications(onEvent: nil)

            #expect(first.catalog.generation != second.catalog.generation)
            #expect(second.residuals.catalogGeneration == second.catalog.generation)
            #expect(fixture.sizeProvider.callCount == 4)
            #expect(fixture.residualBuildCounter.value == 2)
        }
    }

    @Test("重叠 concrete refresh 合并为一个屏障且扫描必须等待完整失效")
    func overlappingConcreteRefreshesFormAScanBarrier() async throws {
        let refreshGate = ApplicationServiceRefreshStepGate()
        let lifecycle = LockedApplicationServiceLifecycleEvents()
        try await withApplicationScanFixture(
            applicationCount: 1,
            refreshStepHook: { step, refreshID in
                await refreshGate.handle(step: step, refreshID: refreshID)
            },
            lifecycleObserver: { lifecycle.append($0) }
        ) { fixture in
            let firstRefresh = Task { await fixture.service.refreshApplications() }
            let refreshID = await refreshGate.waitUntilCatalogInvalidated()

            let overlappingRefresh = Task { await fixture.service.refreshApplications() }
            await lifecycle.waitUntil { events in
                events.contains(.refreshCoalesced(refreshID))
            }

            let scan = Task { await fixture.service.scanApplications(onEvent: nil) }
            await lifecycle.waitUntil { events in
                events.contains(.scanWaitingForRefresh(refreshID))
            }
            #expect(!lifecycle.values.contains(.scanStarted))

            await refreshGate.releaseCatalogInvalidation()
            await firstRefresh.value
            await overlappingRefresh.value
            let snapshot = await scan.value

            let events = lifecycle.values
            #expect(events.filter { $0 == .refreshStarted(refreshID) }.count == 1)
            #expect(events.filter { $0 == .refreshCoalesced(refreshID) }.count == 1)
            #expect(events.filter { $0 == .refreshCompleted(refreshID) }.count == 1)
            let completedIndex = try #require(events.firstIndex(of: .refreshCompleted(refreshID)))
            let scanIndex = try #require(events.firstIndex(of: .scanStarted))
            #expect(completedIndex < scanIndex)
            #expect(snapshot.catalog.applications.count == 1)
        }
    }

    @Test("卸载刷新与 endSession 刷新合并，快速重入扫描等待同一屏障")
    func uninstallEndSessionAndRapidReentryShareRefreshBarrier() async throws {
        let refreshGate = ApplicationServiceRefreshStepGate()
        let lifecycle = LockedApplicationServiceLifecycleEvents()
        try await withApplicationScanFixture(
            applicationCount: 1,
            refreshStepHook: { step, refreshID in
                await refreshGate.handle(step: step, refreshID: refreshID)
            },
            lifecycleObserver: { lifecycle.append($0) }
        ) { fixture in
            let initial = await fixture.service.scanApplications(onEvent: nil)
            let app = try #require(initial.catalog.applications.first)
            lifecycle.removeAll()

            let uninstall = Task {
                await fixture.service.uninstall(app: app, residualItems: [])
            }
            let refreshID = await refreshGate.waitUntilCatalogInvalidated()

            // 与 ViewModel.endSession 的 service refresh 相同：必须并入卸载触发的刷新。
            let endSession = Task { await fixture.service.refreshApplications() }
            await lifecycle.waitUntil { events in
                events.contains(.refreshCoalesced(refreshID))
            }

            let rapidReentry = Task {
                await fixture.service.scanApplications(onEvent: nil)
            }
            await lifecycle.waitUntil { events in
                events.contains(.scanWaitingForRefresh(refreshID))
            }
            #expect(!lifecycle.values.contains(.scanStarted))

            await refreshGate.releaseCatalogInvalidation()
            let report = await uninstall.value
            await endSession.value
            let reenteredSnapshot = await rapidReentry.value

            #expect(report.appRemoved)
            #expect(reenteredSnapshot.catalog.applications.isEmpty)
            let events = lifecycle.values
            #expect(events.filter { $0 == .refreshStarted(refreshID) }.count == 1)
            #expect(events.filter { $0 == .refreshCoalesced(refreshID) }.count == 1)
            let completedIndex = try #require(events.firstIndex(of: .refreshCompleted(refreshID)))
            let scanIndex = try #require(events.firstIndex(of: .scanStarted))
            #expect(completedIndex < scanIndex)
        }
    }

    @Test("已完成快照向新订阅者重放且不重建")
    func completedSnapshotReplaysWithoutRebuild() async throws {
        try await withApplicationScanFixture(applicationCount: 2) { fixture in
            let firstEvents = LockedApplicationScanEvents()
            let secondEvents = LockedApplicationScanEvents()

            let first = await fixture.service.scanApplications { firstEvents.append($0) }
            let second = await fixture.service.scanApplications { secondEvents.append($0) }

            #expect(first.catalog.generation == second.catalog.generation)
            #expect(firstEvents.values == secondEvents.values)
            #expect(fixture.sizeProvider.callCount == 2)
            #expect(fixture.residualBuildCounter.value == 1)
        }
    }

    @Test("完全失败的卸载不失效 composite 与两个底层 store")
    func failedUninstallKeepsSnapshot() async throws {
        try await withApplicationScanFixture(applicationCount: 1) { fixture in
            let first = await fixture.service.scanApplications(onEvent: nil)
            let app = try #require(first.catalog.applications.first)

            let report = await fixture.service.uninstall(
                app: app.withFileIdentity(nil),
                residualItems: []
            )
            let second = await fixture.service.scanApplications(onEvent: nil)

            #expect(!report.appRemoved)
            #expect(report.residualsRemoved == 0)
            #expect(first.catalog.generation == second.catalog.generation)
            #expect(fixture.sizeProvider.callCount == 1)
            #expect(fixture.residualBuildCounter.value == 1)
        }
    }

    @Test("应用目录变化后下一次显式扫描重建 composite")
    func applicationRootChangeRebuildsComposite() async throws {
        try await withApplicationScanFixture(applicationCount: 1) { fixture in
            let first = await fixture.service.scanApplications(onEvent: nil)

            try createApplicationScanFixtureApp(
                name: "Added-Later",
                bundleID: "com.example.added-later",
                root: fixture.applicationsRoot
            )
            let second = await fixture.service.scanApplications(onEvent: nil)

            #expect(first.catalog.applications.count == 1)
            #expect(second.catalog.applications.count == 2)
            #expect(first.catalog.generation != second.catalog.generation)
            #expect(fixture.sizeProvider.callCount == 3)
            #expect(fixture.residualBuildCounter.value == 2)
        }
    }

    @Test("实际卸载应用后失效 composite 与两个底层 store")
    func successfulUninstallInvalidatesSnapshot() async throws {
        try await withApplicationScanFixture(applicationCount: 1) { fixture in
            let first = await fixture.service.scanApplications(onEvent: nil)
            let app = try #require(first.catalog.applications.first)

            let report = await fixture.service.uninstall(app: app, residualItems: [])
            let second = await fixture.service.scanApplications(onEvent: nil)

            #expect(report.appRemoved)
            #expect(first.catalog.generation != second.catalog.generation)
            #expect(second.catalog.applications.isEmpty)
            #expect(fixture.sizeProvider.callCount == 1)
            #expect(fixture.residualBuildCounter.value == 2)
        }
    }

    @Test("仅删除残留的部分成功也失效 composite 与两个底层 store")
    func residualOnlyMutationInvalidatesSnapshot() async throws {
        try await withApplicationScanFixture(applicationCount: 1) { fixture in
            let first = await fixture.service.scanApplications(onEvent: nil)
            let app = try #require(first.catalog.applications.first)
            let caches = fixture.homeRoot
                .appendingPathComponent("Library/Caches", isDirectory: true)
            try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
            let residualURL = caches.appendingPathComponent("com.example.partial")
            try Data(repeating: 0x1, count: 16).write(to: residualURL)
            let residual = ResidualItem(
                path: residualURL.path,
                name: residualURL.lastPathComponent,
                size: 16,
                fileIdentity: try POSIXFileIdentityProvider().identity(at: residualURL.path),
                ownership: .exclusive,
                associatedApplicationKeys: [app.catalogKey],
                evidence: []
            )

            let report = await fixture.service.uninstall(
                app: app,
                residualItems: [residual],
                mode: .residualsOnly
            )
            let second = await fixture.service.scanApplications(onEvent: nil)

            #expect(!report.appRemoved)
            #expect(report.residualsRemoved == 1)
            #expect(first.catalog.generation != second.catalog.generation)
            #expect(fixture.sizeProvider.callCount == 2)
            #expect(fixture.residualBuildCounter.value == 2)
        }
    }

    @Test("刷新中的旧 build 不得发布为当前快照")
    func refreshRejectsStaleInFlightBuild() async throws {
        try await withApplicationScanFixture(applicationCount: 1, gatedResidualBuild: true) { fixture in
            let stale = Task {
                await fixture.service.scanApplications(onEvent: nil)
            }
            await fixture.buildGate.waitUntilStarted()

            await fixture.service.refreshApplications()
            fixture.buildGate.release()
            let staleResult = await stale.value
            let current = await fixture.service.scanApplications(onEvent: nil)

            #expect(staleResult.catalog.applications.isEmpty)
            #expect(current.catalog.applications.count == 1)
            #expect(current.residuals.catalogGeneration == current.catalog.generation)
            #expect(fixture.residualBuildCounter.value == 2)
        }
    }

    @Test("service 释放会取消 build 且 listener 不形成强引用环")
    func releasingServiceDoesNotRetainCompositeBuild() async throws {
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("application-scan-lifecycle-\(UUID().uuidString)", isDirectory: true)
        let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
        let home = temporary.appendingPathComponent("Home", isDirectory: true)
        try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try createApplicationScanFixtureApp(
            name: "Lifecycle",
            bundleID: "com.example.lifecycle",
            root: applications
        )
        defer { try? FileManager.default.removeItem(at: temporary) }

        let gate = ApplicationScanBuildGate()
        let weakService = WeakApplicationScanServiceReference()
        let completion = ApplicationScanCompletionFlag()
        do {
            let sizeProvider = CountingApplicationScanSizeProvider()
            let catalogStore = ApplicationCatalogStore(
                roots: [applications.path],
                sizeProvider: sizeProvider,
                traversalBuilder: EmptyApplicationScanTraversalBuilder(),
                identityProvider: POSIXFileIdentityProvider()
            )
            let roots = ApplicationAssociationRuleStore.defaultRootURLs(homeDirectory: home.path)
            let builder = ResidualDiscoverySnapshotBuilder(
                rootURLs: roots,
                fileSystem: ApplicationScanResidualFileSystem(),
                ruleStore: ApplicationAssociationRuleStore(
                    data: Data(#"{"version":1,"applications":[]}"#.utf8),
                    rootURLs: roots
                ),
                measurementProvider: EmptyApplicationScanMeasurementProvider(),
                buildDidStart: { gate.blockIfNeeded() }
            )
            let service = AppUninstallerService(
                catalogStore: catalogStore,
                residualSnapshotStore: ResidualDiscoverySnapshotStore(builder: builder),
                configuredApplicationRoots: [applications.path],
                identityProvider: POSIXFileIdentityProvider(),
                homeDirectory: home.path
            )
            weakService.value = service
            let listener = LockedApplicationScanEvents()
            let request = Task {
                _ = await service.scanApplications { listener.append($0) }
            }
            Task.detached {
                _ = await request.result
                await completion.markCompleted()
            }
            await gate.waitUntilStarted()
            request.cancel()
            #expect(await waitForApplicationScanCompletion(completion))
        }

        await Task.yield()
        #expect(weakService.value == nil)
        gate.release()
    }
}

private enum RecordedApplicationScanEvent: Equatable {
    case discovered(String, Int64)
    case sizeUpdated(String, Int64)
    case progress(Int, Int)
}

private final class LockedApplicationScanEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [RecordedApplicationScanEvent] = []

    var values: [RecordedApplicationScanEvent] {
        lock.withLock { storage }
    }

    func append(_ event: ApplicationScanEvent) {
        lock.withLock {
            switch event {
            case .discovered(let app):
                storage.append(.discovered(app.name, app.bundleSize))
            case .appSizeUpdated(let key, let size):
                storage.append(.sizeUpdated(key.canonicalPath, size))
            case .associationProgress(let completed, let total):
                storage.append(.progress(completed, total))
            }
        }
    }
}

private final class CountingApplicationScanSizeProvider: ApplicationBundleSizeProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0

    var callCount: Int { lock.withLock { calls } }

    func physicalSize(at appURL: URL) -> Int64? {
        lock.withLock { calls += 1 }
        return 1_024
    }
}

private struct SelectiveApplicationScanSizeProvider: ApplicationBundleSizeProviding {
    let sizesByName: [String: Int64]

    func physicalSize(at appURL: URL) -> Int64? {
        sizesByName[appURL.lastPathComponent]
    }
}

private struct PayloadApplicationScanSizeProvider: ApplicationBundleSizeProviding {
    func physicalSize(at appURL: URL) -> Int64? {
        let payload = appURL.appendingPathComponent("Contents/Payload")
        let size = try? FileManager.default.attributesOfItem(atPath: payload.path)[.size] as? NSNumber
        return size?.int64Value
    }
}

private actor ApplicationScanAsyncTraversalGate {
    private var started = false
    private var released = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        guard !released else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private actor GatedApplicationScanTraversalBuilder: TraversalSnapshotBuilding {
    let gate: ApplicationScanAsyncTraversalGate

    init(gate: ApplicationScanAsyncTraversalGate) {
        self.gate = gate
    }

    func build(root: String) async throws -> TraversalSnapshot {
        await gate.wait()
        return TraversalSnapshot(
            root: root,
            directories: [
                TraversalRootPlanner.normalized(root): DirectorySizeMeasurement(
                    allocatedBytes: 2_048,
                    entryCount: 1,
                    completed: true
                ),
            ],
            identities: [:],
            visitedEntryCount: 1
        )
    }
}

private final class ApplicationScanBuildGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var started = false
    private var released = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    func blockIfNeeded() {
        condition.lock()
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        while !released {
            condition.wait()
        }
        condition.unlock()
    }

    func waitUntilStarted() async {
        await withCheckedContinuation { continuation in
            condition.lock()
            if started {
                condition.unlock()
                continuation.resume()
            } else {
                startWaiters.append(continuation)
                condition.unlock()
            }
        }
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}

private final class ApplicationScanBuildCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }

    func increment() {
        lock.withLock { count += 1 }
    }
}

private final class WeakApplicationScanServiceReference: @unchecked Sendable {
    weak var value: AppUninstallerService?
}

private final class ApplicationScanResidualFileSystem: ResidualDiscoveryFileSystem, @unchecked Sendable {
    private let lock = NSLock()
    private var ioCount = 0

    var totalIOCount: Int { lock.withLock { ioCount } }

    func directoryEntries(at path: String) throws -> [ResidualDirectoryEntry] {
        lock.withLock { ioCount += 1 }
        return []
    }

    func entry(at path: String) throws -> ResidualDirectoryEntry? {
        lock.withLock { ioCount += 1 }
        return nil
    }

    func data(at path: String) -> Data? {
        lock.withLock { ioCount += 1 }
        return nil
    }

    func rootSignature(at path: String) -> ResidualRootSignature {
        ResidualRootSignature(path: path, exists: true, modificationNanoseconds: 1)
    }
}

private struct EmptyApplicationScanMeasurementProvider: ResidualPathMeasurementProviding {
    func measurements(
        for facts: [ResidualCandidateFact],
        plannedRoots: [String]
    ) async -> ResidualMeasurementBatch {
        ResidualMeasurementBatch(measurements: [:])
    }
}

private actor EmptyApplicationScanTraversalBuilder: TraversalSnapshotBuilding {
    func build(root: String) async throws -> TraversalSnapshot {
        TraversalSnapshot(root: root, directories: [:], identities: [:], visitedEntryCount: 0)
    }
}

private actor ApplicationScanCompletionFlag {
    private var completed = false

    func markCompleted() { completed = true }
    var isCompleted: Bool { completed }
}

private actor ApplicationScanCompletionQueue {
    private var snapshots: [ApplicationScanSnapshot] = []
    private var waiters: [CheckedContinuation<ApplicationScanSnapshot, Never>] = []

    func append(_ snapshot: ApplicationScanSnapshot) {
        if let waiter = waiters.first {
            waiters.removeFirst()
            waiter.resume(returning: snapshot)
        } else {
            snapshots.append(snapshot)
        }
    }

    func next() async -> ApplicationScanSnapshot {
        if let snapshot = snapshots.first {
            snapshots.removeFirst()
            return snapshot
        }
        return await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

private actor ApplicationScanFinishGate {
    private var targetBuildID: UUID?
    private var arrivalCount = 0
    private var arrivalWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var finishWaiters: [CheckedContinuation<Void, Never>] = []

    func wait(buildID: UUID) async {
        if targetBuildID == nil {
            targetBuildID = buildID
        }
        guard targetBuildID == buildID else { return }

        arrivalCount += 1
        let ready = arrivalWaiters.filter { arrivalCount >= $0.count }
        arrivalWaiters.removeAll { arrivalCount >= $0.count }
        ready.forEach { $0.continuation.resume() }
        await withCheckedContinuation { continuation in
            finishWaiters.append(continuation)
        }
    }

    func waitUntilArrivalCount(_ count: Int) async {
        guard arrivalCount < count else { return }
        await withCheckedContinuation { continuation in
            arrivalWaiters.append((count, continuation))
        }
    }

    func releaseOne() {
        guard let waiter = finishWaiters.first else { return }
        finishWaiters.removeFirst()
        waiter.resume()
    }

    func releaseAll() {
        let waiters = finishWaiters
        finishWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private func waitForApplicationScanCompletion(
    _ flag: ApplicationScanCompletionFlag,
    attempts: Int = 40
) async -> Bool {
    for _ in 0..<attempts {
        if await flag.isCompleted { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return await flag.isCompleted
}

private struct ApplicationScanFixture: Sendable {
    let service: AppUninstallerService
    let applicationsRoot: URL
    let homeRoot: URL
    let sizeProvider: CountingApplicationScanSizeProvider
    let fileSystem: ApplicationScanResidualFileSystem
    let residualBuildCounter: ApplicationScanBuildCounter
    let buildGate: ApplicationScanBuildGate
}

private func withApplicationScanFixture(
    applicationCount: Int,
    gatedResidualBuild: Bool = false,
    finishWaiterHook: (@Sendable (UUID) async -> Void)? = nil,
    refreshStepHook: (@Sendable (AppUninstallerService.RefreshStep, UUID) async -> Void)? = nil,
    lifecycleObserver: (@Sendable (AppUninstallerService.LifecycleEvent) -> Void)? = nil,
    operation: (ApplicationScanFixture) async throws -> Void
) async throws {
    let temporary = FileManager.default.temporaryDirectory
        .appendingPathComponent("application-scan-service-\(UUID().uuidString)", isDirectory: true)
    let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
    let home = temporary.appendingPathComponent("Home", isDirectory: true)
    try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temporary) }

    for index in 0..<applicationCount {
        try createApplicationScanFixtureApp(
            name: String(format: "App-%03d", index),
            bundleID: String(format: "com.example.app%03d", index),
            root: applications
        )
    }

    let sizeProvider = CountingApplicationScanSizeProvider()
    let catalogStore = ApplicationCatalogStore(
        roots: [applications.path],
        sizeProvider: sizeProvider,
        traversalBuilder: EmptyApplicationScanTraversalBuilder(),
        identityProvider: POSIXFileIdentityProvider()
    )
    let roots = ApplicationAssociationRuleStore.defaultRootURLs(homeDirectory: home.path)
    let fileSystem = ApplicationScanResidualFileSystem()
    let buildCounter = ApplicationScanBuildCounter()
    let gate = ApplicationScanBuildGate()
    let emptyRules = Data(#"{"version":1,"applications":[]}"#.utf8)
    let ruleStore = ApplicationAssociationRuleStore(data: emptyRules, rootURLs: roots)
    let builder = ResidualDiscoverySnapshotBuilder(
        rootURLs: roots,
        fileSystem: fileSystem,
        ruleStore: ruleStore,
        measurementProvider: EmptyApplicationScanMeasurementProvider(),
        buildDidStart: {
            buildCounter.increment()
            if gatedResidualBuild { gate.blockIfNeeded() }
        }
    )
    let residualStore = ResidualDiscoverySnapshotStore(builder: builder)
    let deletionExecutor = RecordingSecureDeletionExecutor(onExecute: { invocation in
        try? FileManager.default.removeItem(atPath: invocation.target.canonicalPath)
    })
    let service = AppUninstallerService(
        catalogStore: catalogStore,
        residualSnapshotStore: residualStore,
        configuredApplicationRoots: [applications.path],
        identityProvider: POSIXFileIdentityProvider(),
        homeDirectory: home.path,
        finishWaiterHook: finishWaiterHook,
        refreshStepHook: refreshStepHook,
        lifecycleObserver: lifecycleObserver,
        executor: deletionExecutor
    )

    try await operation(ApplicationScanFixture(
        service: service,
        applicationsRoot: applications,
        homeRoot: home,
        sizeProvider: sizeProvider,
        fileSystem: fileSystem,
        residualBuildCounter: buildCounter,
        buildGate: gate
    ))
}

private actor ApplicationServiceRefreshStepGate {
    private var refreshID: UUID?
    private var arrivalWaiters: [CheckedContinuation<UUID, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func handle(step: AppUninstallerService.RefreshStep, refreshID: UUID) async {
        guard step == .catalogInvalidated else { return }
        self.refreshID = refreshID
        let waiters = arrivalWaiters
        arrivalWaiters.removeAll()
        waiters.forEach { $0.resume(returning: refreshID) }
        await withCheckedContinuation { releaseContinuation = $0 }
    }

    func waitUntilCatalogInvalidated() async -> UUID {
        if let refreshID { return refreshID }
        return await withCheckedContinuation { arrivalWaiters.append($0) }
    }

    func releaseCatalogInvalidation() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private final class LockedApplicationServiceLifecycleEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [AppUninstallerService.LifecycleEvent] = []
    private var waiters: [(
        @Sendable ([AppUninstallerService.LifecycleEvent]) -> Bool,
        CheckedContinuation<Void, Never>
    )] = []

    var values: [AppUninstallerService.LifecycleEvent] {
        lock.withLock { storage }
    }

    func append(_ event: AppUninstallerService.LifecycleEvent) {
        let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            storage.append(event)
            let ready = waiters.filter { $0.0(storage) }.map(\.1)
            waiters.removeAll { $0.0(storage) }
            return ready
        }
        ready.forEach { $0.resume() }
    }

    func waitUntil(
        _ predicate: @escaping @Sendable ([AppUninstallerService.LifecycleEvent]) -> Bool
    ) async {
        if predicate(values) { return }
        await withCheckedContinuation { continuation in
            lock.withLock {
                if predicate(storage) {
                    continuation.resume()
                } else {
                    waiters.append((predicate, continuation))
                }
            }
        }
    }

    func removeAll() {
        lock.withLock { storage.removeAll() }
    }
}

@discardableResult
private func createApplicationScanFixtureApp(
    name: String,
    bundleID: String,
    root: URL
) throws -> URL {
    let contents = root
        .appendingPathComponent("\(name).app", isDirectory: true)
        .appendingPathComponent("Contents", isDirectory: true)
    try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
    let data = try PropertyListSerialization.data(
        fromPropertyList: [
            "CFBundleIdentifier": bundleID,
            "CFBundleDisplayName": name,
            "CFBundleShortVersionString": "1.0",
        ],
        format: .xml,
        options: 0
    )
    try data.write(to: contents.appendingPathComponent("Info.plist"))
    return contents.deletingLastPathComponent()
}
