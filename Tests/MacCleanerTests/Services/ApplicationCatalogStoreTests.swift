import Foundation
import Testing
@testable import MacCleanerCore

@Suite(.serialized)
struct ApplicationCatalogStoreTests {
    @Test("默认根只包含系统级与用户级 Applications")
    func defaultRootsExcludeSystemApplications() {
        #expect(ApplicationCatalogStore.defaultRoots(homeDirectory: "/tmp/home") == [
            "/Applications",
            "/tmp/home/Applications",
        ])
    }

    @Test("仅发现直接 app 与一层分类目录 app")
    func discoversOnlyDirectAndOneLevelApplications() async throws {
        try await withCatalogTemporaryDirectory { temporary in
            let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
            let userApplications = temporary.appendingPathComponent("UserApplications", isDirectory: true)
            let systemApplications = temporary.appendingPathComponent("SystemApplications", isDirectory: true)
            try createDirectory(applications)
            try createDirectory(userApplications)
            try createDirectory(systemApplications)

            _ = try createApplication(named: "Direct", bundleID: "com.example.direct", in: applications)
            let category = applications.appendingPathComponent("Utilities", isDirectory: true)
            _ = try createApplication(named: "Nested", bundleID: "com.example.nested", in: category)
            let tooDeep = category.appendingPathComponent("More", isDirectory: true)
            _ = try createApplication(named: "TooDeep", bundleID: "com.example.deep", in: tooDeep)
            _ = try createApplication(named: "User", bundleID: "com.example.user", in: userApplications)
            _ = try createApplication(named: "System", bundleID: "com.example.system", in: systemApplications)

            let store = makeStore(
                roots: [applications, userApplications],
                sizes: ConstantApplicationBundleSizeProvider(size: 1)
            )
            let catalog = try await store.catalog()

            #expect(Set(catalog.applications.map(\.bundleID)) == [
                "com.example.direct",
                "com.example.nested",
                "com.example.user",
            ])
        }
    }

    @Test("canonical path 去重且同 bundle ID 的不同路径分别保留")
    func canonicalPathDeduplicatesButBundleIdentifierDoesNot() async throws {
        try await withCatalogTemporaryDirectory { temporary in
            let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
            try createDirectory(applications)
            let first = try createApplication(named: "First", bundleID: "com.example.shared", in: applications)
            let second = try createApplication(named: "Second", bundleID: "com.example.shared", in: applications)
            let aliasedRoot = temporary.appendingPathComponent("AliasedApplications", isDirectory: true)
            try FileManager.default.createSymbolicLink(
                at: aliasedRoot,
                withDestinationURL: applications
            )

            let store = makeStore(
                roots: [applications, aliasedRoot],
                sizes: ConstantApplicationBundleSizeProvider(size: 1)
            )
            let firstCatalog = try await store.catalog()
            let firstKeys = Set(firstCatalog.applications.map(\.catalogKey))

            #expect(firstCatalog.applications.count == 2)
            #expect(firstCatalog.byBundleIdentifier["com.example.shared"]?.count == 2)
            #expect(firstKeys.map(\.canonicalPath).contains(first.resolvingSymlinksInPath().path))
            #expect(firstKeys.map(\.canonicalPath).contains(second.resolvingSymlinksInPath().path))

            await store.refresh()
            let refreshedKeys = Set(try await store.catalog().applications.map(\.catalogKey))
            #expect(refreshedKeys == firstKeys)
        }
    }

    @Test("坏 plist 只记录诊断并继续扫描")
    func invalidPlistProducesDiagnosticWithoutStoppingBuild() async throws {
        try await withCatalogTemporaryDirectory { temporary in
            let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
            try createDirectory(applications)
            _ = try createApplication(named: "Good", bundleID: "com.example.good", in: applications)
            let bad = applications.appendingPathComponent("Bad.app", isDirectory: true)
            let contents = bad.appendingPathComponent("Contents", isDirectory: true)
            try createDirectory(contents)
            try Data("not a plist".utf8).write(to: contents.appendingPathComponent("Info.plist"))

            let store = makeStore(
                roots: [applications],
                sizes: ConstantApplicationBundleSizeProvider(size: 1)
            )
            let catalog = try await store.catalog()

            #expect(catalog.applications.map(\.bundleID) == ["com.example.good"])
            #expect(catalog.diagnostics.contains {
                $0.path == bad.resolvingSymlinksInPath().path && $0.reason == .invalidInfoPlist
            })
        }
    }

    @Test("指向配置根外的 app 符号链接不进入 catalog")
    func excludesApplicationSymlinksOutsideConfiguredRoots() async throws {
        try await withCatalogTemporaryDirectory { temporary in
            let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
            let external = temporary.appendingPathComponent("External", isDirectory: true)
            try createDirectory(applications)
            let externalApp = try createApplication(
                named: "External",
                bundleID: "com.example.external",
                in: external
            )
            try FileManager.default.createSymbolicLink(
                at: applications.appendingPathComponent("External.app"),
                withDestinationURL: externalApp
            )

            let store = makeStore(
                roots: [applications],
                sizes: ConstantApplicationBundleSizeProvider(size: 1)
            )
            let catalog = try await store.catalog()

            #expect(catalog.applications.isEmpty)
        }
    }

    @Test("类型检查后变成根外符号链接的 app 会在 canonicalize 后拒绝")
    func rejectsApplicationReplacedByOutsideSymlinkBeforeCanonicalization() async throws {
        try await withCatalogTemporaryDirectory { temporary in
            let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
            let candidate = try createApplication(
                named: "Candidate",
                bundleID: "com.example.candidate",
                in: applications
            )
            let external = temporary.appendingPathComponent("External", isDirectory: true)
            let externalApp = try createApplication(
                named: "External",
                bundleID: "com.example.external",
                in: external
            )
            let canonicalizer = ReplacingCatalogCanonicalizer(
                candidate: candidate,
                replacement: externalApp
            )
            let sizes = RecordingApplicationBundleSizeProvider(size: 100)
            let traversals = CatalogCountingTraversalSnapshotBuilder(sizes: [:])
            let store = ApplicationCatalogStore(
                roots: [applications.path],
                sizeProvider: sizes,
                traversalBuilder: traversals,
                identityProvider: StubFileIdentityProvider(),
                pathCanonicalizer: { [canonicalizer] url in
                    canonicalizer.canonicalPath(url)
                }
            )

            let catalog = try await store.catalog()

            #expect(catalog.applications.isEmpty)
            #expect(catalog.diagnostics.contains {
                $0.reason == .outsideConfiguredRoot
                    && $0.detail.contains(canonicalPath(externalApp))
            })
            #expect(sizes.requestedPaths.isEmpty)
            #expect(await traversals.totalBuildCount == 0)
        }
    }

    @Test("本地化名称优先级与既有 resolvedName 一致")
    func localizedDisplayNameHasHighestPriority() async throws {
        try await withCatalogTemporaryDirectory { temporary in
            let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
            try createDirectory(applications)
            _ = try createApplication(
                named: "FileName",
                bundleID: "com.vendor.product",
                in: applications,
                displayName: "Plist Display",
                bundleName: "Plist Name",
                executableName: "ProductExecutable",
                localizedInfo: [
                    "CFBundleDisplayName": "本地化显示名",
                    "CFBundleName": "本地化名称",
                ]
            )

            let store = makeStore(
                roots: [applications],
                sizes: ConstantApplicationBundleSizeProvider(size: 1)
            )
            let catalog = try await store.catalog()
            let app = try #require(catalog.applications.first)

            #expect(app.name == "本地化显示名")
            #expect(app.executableName == "ProductExecutable")
            #expect(app.vendorToken == "vendor")
            #expect(app.productToken == "product")
            #expect(catalog.byNormalizedName["本地化显示名"] == [app.catalogKey])
            #expect(catalog.byExecutableName["productexecutable"] == [app.catalogKey])
            #expect(catalog.byVendorProductToken["vendor"] == [app.catalogKey])
            #expect(catalog.byVendorProductToken["product"] == [app.catalogKey])
        }
    }

    @Test("Spotlight 命中不启动遍历")
    func spotlightHitDoesNotTraverseBundle() async throws {
        try await withCatalogTemporaryDirectory { temporary in
            let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
            try createDirectory(applications)
            let appURL = try createApplication(named: "Hit", bundleID: "com.example.hit", in: applications)
            let sizes = StubApplicationBundleSizeProvider(values: [canonicalPath(appURL): 42_000])
            let traversals = CatalogCountingTraversalSnapshotBuilder(sizes: [:])
            let store = ApplicationCatalogStore(
                roots: [applications.path],
                sizeProvider: sizes,
                traversalBuilder: traversals,
                identityProvider: StubFileIdentityProvider()
            )

            let catalog = try await store.catalog()

            #expect(catalog.applications.first?.bundleSize == 42_000)
            #expect(await traversals.totalBuildCount == 0)
        }
    }

    @Test("metadata catalog 解析应用事实但不查询大小或遍历 bundle")
    func metadataCatalogSkipsAllBundleSizeWork() async throws {
        try await withCatalogTemporaryDirectory { temporary in
            let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
            try createDirectory(applications)
            _ = try createApplication(
                named: "Metadata",
                bundleID: "com.example.metadata",
                in: applications,
                executableName: "MetadataExec"
            )
            let sizes = RecordingApplicationBundleSizeProvider(size: 123)
            let traversals = CatalogCountingTraversalSnapshotBuilder(sizes: [:])
            let store = ApplicationCatalogStore(
                roots: [applications.path],
                sizeProvider: sizes,
                traversalBuilder: traversals,
                identityProvider: StubFileIdentityProvider()
            )

            let catalog = try await store.metadataCatalog()
            let app = try #require(catalog.applications.first)

            #expect(app.bundleID == "com.example.metadata")
            #expect(app.executableName == "MetadataExec")
            #expect(app.bundleSize == 0)
            #expect(sizes.requestedPaths.isEmpty)
            #expect(await traversals.totalBuildCount == 0)
        }
    }

    @Test("并发 metadata 调用共享一次解析且 refresh 清除会话缓存")
    func concurrentMetadataCallsShareBuildAndRefreshInvalidatesCache() async throws {
        try await withCatalogTemporaryDirectory { temporary in
            let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
            try createDirectory(applications)
            _ = try createApplication(
                named: "Shared Metadata",
                bundleID: "com.example.shared-metadata",
                in: applications
            )
            let identities = CountingCatalogIdentityProvider(delay: 0.05)
            let store = ApplicationCatalogStore(
                roots: [applications.path],
                sizeProvider: RecordingApplicationBundleSizeProvider(size: 1),
                traversalBuilder: CatalogCountingTraversalSnapshotBuilder(sizes: [:]),
                identityProvider: identities
            )

            async let first = store.metadataCatalog()
            async let second = store.metadataCatalog()
            let (firstCatalog, secondCatalog) = try await (first, second)

            #expect(firstCatalog.generation == secondCatalog.generation)
            #expect(identities.callCount == 1)

            await store.refresh()
            let refreshed = try await store.metadataCatalog()
            #expect(refreshed.generation != firstCatalog.generation)
            #expect(identities.callCount == 2)
        }
    }

    @Test("refresh 取消在途 metadata build 且旧 generation 不会提交")
    func refreshCancelsInFlightMetadataBuild() async throws {
        try await withCatalogTemporaryDirectory { temporary in
            let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
            try createDirectory(applications)
            _ = try createApplication(
                named: "Metadata Generation",
                bundleID: "com.example.metadata-generation",
                in: applications
            )
            let identities = GatedMetadataIdentityProvider()
            let store = ApplicationCatalogStore(
                roots: [applications.path],
                sizeProvider: RecordingApplicationBundleSizeProvider(size: 1),
                traversalBuilder: CatalogCountingTraversalSnapshotBuilder(sizes: [:]),
                identityProvider: identities
            )
            let old = Task { try await store.metadataCatalog() }
            await identities.waitUntilFirstCallStarts()

            await store.refresh()
            let refreshed = try await store.metadataCatalog()
            identities.releaseFirstCall()

            do {
                _ = try await old.value
                Issue.record("refresh 后旧 metadata generation 不应返回")
            } catch is CancellationError {
                // Expected.
            }
            let cached = try await store.metadataCatalog()
            #expect(cached.generation == refreshed.generation)
            #expect(identities.callCount == 2)
        }
    }

    @Test("metadata 与完整 catalog 并发互不取消且完整结果随后可复用")
    func metadataAndFullCatalogBuildsRemainIndependent() async throws {
        try await withCatalogTemporaryDirectory { temporary in
            let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
            try createDirectory(applications)
            _ = try createApplication(
                named: "Independent",
                bundleID: "com.example.independent",
                in: applications
            )
            let sizes = GatedApplicationBundleSizeProvider(size: 77)
            let store = ApplicationCatalogStore(
                roots: [applications.path],
                sizeProvider: sizes,
                traversalBuilder: CatalogCountingTraversalSnapshotBuilder(sizes: [:]),
                identityProvider: StubFileIdentityProvider()
            )
            let fullTask = Task { try await store.catalog() }
            await sizes.waitUntilFirstCallStarts()

            let metadata = try await store.metadataCatalog()
            #expect(metadata.applications.first?.bundleSize == 0)

            sizes.releaseFirstCall()
            let full = try await fullTask.value
            #expect(full.applications.first?.bundleSize == 77)

            let reused = try await store.metadataCatalog()
            #expect(reused.generation == full.generation)
            #expect(reused.applications.first?.bundleSize == 77)
            #expect(sizes.totalCallCount == 1)
        }
    }

    @Test("Spotlight nil 与 0 只按缺失 app 根校准")
    func spotlightMissesTraverseOnlyMissingBundles() async throws {
        try await withCatalogTemporaryDirectory { temporary in
            let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
            try createDirectory(applications)
            let nilApp = try createApplication(named: "Nil", bundleID: "com.example.nil", in: applications)
            let zeroApp = try createApplication(named: "Zero", bundleID: "com.example.zero", in: applications)
            let nilPath = canonicalPath(nilApp)
            let zeroPath = canonicalPath(zeroApp)
            let sizes = StubApplicationBundleSizeProvider(values: [zeroPath: 0])
            let traversals = CatalogCountingTraversalSnapshotBuilder(sizes: [nilPath: 12, zeroPath: 34])
            let store = ApplicationCatalogStore(
                roots: [applications.path],
                sizeProvider: sizes,
                traversalBuilder: traversals,
                identityProvider: StubFileIdentityProvider()
            )

            let catalog = try await store.catalog()

            #expect(Dictionary(uniqueKeysWithValues: catalog.applications.map { ($0.path, $0.bundleSize) }) == [
                nilPath: 12,
                zeroPath: 34,
            ])
            #expect(Set(await traversals.builtRoots) == [nilPath, zeroPath])
            #expect(!(await traversals.builtRoots).contains(applications.path))
        }
    }

    @Test("Spotlight hit 立即发布，miss 校准后发布")
    func publishesHitsBeforeCalibratedMisses() async throws {
        try await withCatalogTemporaryDirectory { temporary in
            let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
            try createDirectory(applications)
            let miss = try createApplication(named: "A-Miss", bundleID: "com.example.miss", in: applications)
            let hit = try createApplication(named: "Z-Hit", bundleID: "com.example.hit", in: applications)
            let missPath = canonicalPath(miss)
            let hitPath = canonicalPath(hit)
            let events = LockedCatalogEvents()
            let store = ApplicationCatalogStore(
                roots: [applications.path],
                sizeProvider: StubApplicationBundleSizeProvider(values: [hitPath: 111]),
                traversalBuilder: CatalogCountingTraversalSnapshotBuilder(sizes: [missPath: 222]),
                identityProvider: StubFileIdentityProvider()
            )

            _ = try await store.catalog { app in
                events.append(name: app.name, size: app.bundleSize)
            }

            #expect(events.values == [
                CatalogEvent(name: "Z-Hit", size: 111),
                CatalogEvent(name: "A-Miss", size: 222),
            ])
        }
    }

    @Test("并发 catalog 调用共享 build task")
    func concurrentCatalogCallsShareBuildTask() async throws {
        try await withCatalogTemporaryDirectory { temporary in
            let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
            try createDirectory(applications)
            let appURL = try createApplication(named: "Shared", bundleID: "com.example.shared", in: applications)
            let appPath = canonicalPath(appURL)
            let traversals = CatalogCountingTraversalSnapshotBuilder(sizes: [appPath: 99], delayNanoseconds: 50_000_000)
            let store = ApplicationCatalogStore(
                roots: [applications.path],
                sizeProvider: StubApplicationBundleSizeProvider(values: [:]),
                traversalBuilder: traversals,
                identityProvider: StubFileIdentityProvider()
            )

            async let first = store.catalog()
            async let second = store.catalog()
            let (firstCatalog, secondCatalog) = try await (first, second)

            #expect(firstCatalog.generation == secondCatalog.generation)
            #expect(await traversals.totalBuildCount == 1)
        }
    }

    @Test("晚订阅者 replay 挂起时仍按序收到 replay 与后续 live 事件")
    func suspendedLateListenerReceivesCompleteOrderedDelivery() async throws {
        try await withCatalogTemporaryDirectory { temporary in
            let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
            try createDirectory(applications)
            _ = try createApplication(named: "A-First", bundleID: "com.example.first", in: applications)
            _ = try createApplication(named: "B-Second", bundleID: "com.example.second", in: applications)
            let sizes = SecondCallGatedApplicationBundleSizeProvider(size: 41)
            let firstEvents = SuspendedCatalogReplayRecorder()
            let secondEvents = SuspendedCatalogReplayRecorder(suspendsOn: "A-First")
            let store = ApplicationCatalogStore(
                roots: [applications.path],
                sizeProvider: sizes,
                traversalBuilder: CatalogCountingTraversalSnapshotBuilder(sizes: [:]),
                identityProvider: StubFileIdentityProvider()
            )
            let first = Task {
                let delivery = AsyncStream.makeStream(of: InstalledApp.self)
                let consumer = Task {
                    for await app in delivery.stream { await firstEvents.receive(app) }
                }
                let catalog = try await store.catalog { delivery.continuation.yield($0) }
                delivery.continuation.finish()
                await consumer.value
                return catalog
            }
            await sizes.waitUntilSecondCallStarts()

            let second = Task {
                let delivery = AsyncStream.makeStream(of: InstalledApp.self)
                let handler: ApplicationCatalogStore.DiscoveryHandler = {
                    delivery.continuation.yield($0)
                }
                let synchronousHandler: @Sendable (InstalledApp) -> Void = handler
                let consumer = Task {
                    for await app in delivery.stream { await secondEvents.receive(app) }
                }
                let catalog = try await store.catalog(onDiscovered: synchronousHandler)
                delivery.continuation.finish()
                await consumer.value
                return catalog
            }
            await secondEvents.waitUntilSuspended()
            sizes.releaseSecondCall()
            await firstEvents.waitUntilReceived("B-Second")
            await secondEvents.release()
            let (firstCatalog, secondCatalog) = try await (first.value, second.value)

            #expect(firstCatalog.generation == secondCatalog.generation)
            #expect(await firstEvents.names == ["A-First", "B-Second"])
            #expect(await secondEvents.names == ["A-First", "B-Second"])
            #expect(sizes.totalCallCount == 2)
        }
    }

    @Test("单个 waiter 取消会移除 listener 但共享 build 继续")
    func cancellingOneWaiterKeepsSharedBuildAlive() async throws {
        try await withCatalogTemporaryDirectory { temporary in
            let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
            try createDirectory(applications)
            _ = try createApplication(named: "Shared", bundleID: "com.example.shared", in: applications)
            let sizes = GatedApplicationBundleSizeProvider(size: 53)
            let cancelledEvents = LockedCatalogEvents()
            let cancelledCompletion = CatalogCompletionFlag()
            let store = ApplicationCatalogStore(
                roots: [applications.path],
                sizeProvider: sizes,
                traversalBuilder: CatalogCountingTraversalSnapshotBuilder(sizes: [:]),
                identityProvider: StubFileIdentityProvider()
            )
            let cancelled = Task {
                try await store.catalog { app in
                    cancelledEvents.append(name: app.name, size: app.bundleSize)
                }
            }
            Task.detached {
                _ = await cancelled.result
                await cancelledCompletion.markCompleted()
            }
            await sizes.waitUntilFirstCallStarts()
            let survivor = Task { try await store.catalog() }
            await Task.yield()

            cancelled.cancel()
            let cancelledPromptly = await waitForCatalogCompletion(cancelledCompletion)
            sizes.releaseFirstCall()
            let catalog = try await survivor.value

            #expect(cancelledPromptly)
            #expect(catalog.applications.map(\.name) == ["Shared"])
            #expect(cancelledEvents.values.isEmpty)
            #expect(!sizes.firstCallWasCancelled)
            #expect(sizes.totalCallCount == 1)
        }
    }

    @Test("失败 build 不进入 catalog 缓存")
    func buildFailureIsNotCached() async throws {
        try await withCatalogTemporaryDirectory { temporary in
            let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
            try createDirectory(applications)
            let app = try createApplication(named: "Retry", bundleID: "com.example.retry", in: applications)
            let appPath = canonicalPath(app)
            let traversals = FailOnceCatalogTraversalSnapshotBuilder(size: 65)
            let store = ApplicationCatalogStore(
                roots: [applications.path],
                sizeProvider: StubApplicationBundleSizeProvider(values: [:]),
                traversalBuilder: traversals,
                identityProvider: StubFileIdentityProvider()
            )

            do {
                _ = try await store.catalog()
                Issue.record("第一次 build 应失败")
            } catch is CancellationError {
                // Expected.
            }
            let retried = try await store.catalog()

            #expect(retried.applications.first?.path == appPath)
            #expect(retried.applications.first?.bundleSize == 65)
            #expect(await traversals.totalBuildCount == 2)
        }
    }

    @Test("只有根 mtime 变化或 refresh 才失效")
    func cacheInvalidatesOnRootModificationOrRefresh() async throws {
        try await withCatalogTemporaryDirectory { temporary in
            let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
            try createDirectory(applications)
            _ = try createApplication(named: "First", bundleID: "com.example.first", in: applications)
            let store = makeStore(
                roots: [applications],
                sizes: ConstantApplicationBundleSizeProvider(size: 1)
            )

            let first = try await store.catalog()
            let cached = try await store.catalog()
            #expect(cached.generation == first.generation)

            _ = try createApplication(named: "Second", bundleID: "com.example.second", in: applications)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: 5)],
                ofItemAtPath: applications.path
            )
            let modified = try await store.catalog()
            #expect(modified.generation != first.generation)
            #expect(modified.applications.count == 2)

            await store.refresh()
            let refreshed = try await store.catalog()
            #expect(refreshed.generation != modified.generation)
        }
    }

    @Test("refresh 取消旧 generation 并允许新 generation 完成")
    func refreshCancelsOldGeneration() async throws {
        try await withCatalogTemporaryDirectory { temporary in
            let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
            try createDirectory(applications)
            let appURL = try createApplication(named: "Refresh", bundleID: "com.example.refresh", in: applications)
            let appPath = canonicalPath(appURL)
            let traversals = RefreshAwareTraversalSnapshotBuilder(size: 88)
            let store = ApplicationCatalogStore(
                roots: [applications.path],
                sizeProvider: StubApplicationBundleSizeProvider(values: [:]),
                traversalBuilder: traversals,
                identityProvider: StubFileIdentityProvider()
            )
            let oldGeneration = Task { try await store.catalog() }
            await traversals.waitUntilFirstBuildStarts()

            await store.refresh()
            let refreshed = try await store.catalog()

            #expect(refreshed.applications.first?.path == appPath)
            #expect(refreshed.applications.first?.bundleSize == 88)
            #expect(await traversals.totalBuildCount == 2)
            do {
                _ = try await oldGeneration.value
                Issue.record("旧 generation 应被 refresh 取消")
            } catch is CancellationError {
                // Expected.
            }
        }
    }

    @Test("refresh 发生在最后一次 Spotlight 查询期间时旧 catalog 不会返回或发布")
    func refreshRejectsOldGenerationBlockedInLastSizeLookup() async throws {
        try await withCatalogTemporaryDirectory { temporary in
            let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
            try createDirectory(applications)
            _ = try createApplication(
                named: "Generation",
                bundleID: "com.example.generation",
                in: applications
            )
            let sizes = GatedApplicationBundleSizeProvider(size: 77)
            let oldEvents = LockedCatalogEvents()
            let store = ApplicationCatalogStore(
                roots: [applications.path],
                sizeProvider: sizes,
                traversalBuilder: CatalogCountingTraversalSnapshotBuilder(sizes: [:]),
                identityProvider: StubFileIdentityProvider()
            )
            let oldGeneration = Task {
                try await store.catalog { app in
                    oldEvents.append(name: app.name, size: app.bundleSize)
                }
            }
            await sizes.waitUntilFirstCallStarts()

            await store.refresh()
            let refreshed = try await store.catalog()
            sizes.releaseFirstCall()

            do {
                _ = try await oldGeneration.value
                Issue.record("旧 generation 不应在 refresh 后返回 stale catalog")
            } catch is CancellationError {
                // Expected.
            }
            let cached = try await store.catalog()
            #expect(cached.generation == refreshed.generation)
            #expect(oldEvents.values.isEmpty)
        }
    }

    @Test("store 释放会取消不合作 build 且不保留 listener")
    func releasingStoreCancelsBuildAndReleasesListener() async throws {
        try await withCatalogTemporaryDirectory { temporary in
            let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
            try createDirectory(applications)
            _ = try createApplication(
                named: "Lifecycle",
                bundleID: "com.example.lifecycle",
                in: applications
            )
            let sizes = GatedApplicationBundleSizeProvider(size: 91)
            let storeReference = WeakCatalogReference<ApplicationCatalogStore>()
            let listenerReference = WeakCatalogReference<CatalogListenerProbe>()
            let requestCompletion = CatalogCompletionFlag()

            do {
                let store = ApplicationCatalogStore(
                    roots: [applications.path],
                    sizeProvider: sizes,
                    traversalBuilder: CatalogCountingTraversalSnapshotBuilder(sizes: [:]),
                    identityProvider: StubFileIdentityProvider()
                )
                let listener = CatalogListenerProbe()
                storeReference.value = store
                listenerReference.value = listener
                let request = Task {
                    try await store.catalog { [listener] _ in
                        listener.recordEvent()
                    }
                }
                Task.detached {
                    _ = await request.result
                    await requestCompletion.markCompleted()
                }
                await sizes.waitUntilFirstCallStarts()

                request.cancel()
                #expect(await waitForCatalogCompletion(requestCompletion))
            }

            await Task.yield()
            #expect(storeReference.value == nil)
            #expect(listenerReference.value == nil)

            sizes.releaseFirstCall()
            await sizes.waitUntilFirstCallFinishes()
            #expect(sizes.firstCallWasCancelled)
        }
    }

    @Test("一层分类目录 mtime 变化会使 catalog 失效")
    func categoryModificationInvalidatesCatalog() async throws {
        try await withCatalogTemporaryDirectory { temporary in
            let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
            let category = applications.appendingPathComponent("Utilities", isDirectory: true)
            try createDirectory(category)
            _ = try createApplication(named: "First", bundleID: "com.example.first", in: category)
            let store = makeStore(
                roots: [applications],
                sizes: ConstantApplicationBundleSizeProvider(size: 1)
            )
            let first = try await store.catalog()

            _ = try createApplication(named: "Second", bundleID: "com.example.second", in: category)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: 5)],
                ofItemAtPath: category.path
            )
            let modified = try await store.catalog()

            #expect(modified.generation != first.generation)
            #expect(modified.applications.count == 2)
        }
    }

    @Test("旧 InstalledApp initializer 与身份复制保持兼容")
    func installedAppCompatibilityInitializerPreservesNewFields() {
        let identity = FileIdentity(device: 1, inode: 2, kind: .directory)
        let app = InstalledApp(
            name: "Demo",
            bundleID: "com.vendor.demo",
            version: "1.0",
            path: "/Applications/../Applications/Demo.app",
            bundleSize: 123
        )
        let copied = app.withFileIdentity(identity)

        #expect(app.catalogKey == ApplicationCatalogKey(
            bundleIdentifier: "com.vendor.demo",
            canonicalPath: "/Applications/Demo.app"
        ))
        #expect(app.path == "/Applications/../Applications/Demo.app")
        #expect(copied.id == app.id)
        #expect(copied.catalogKey == app.catalogKey)
        #expect(copied.vendorToken == "vendor")
        #expect(copied.productToken == "demo")
        #expect(copied.fileIdentity == identity)
    }
}

private struct ConstantApplicationBundleSizeProvider: ApplicationBundleSizeProviding {
    let size: Int64

    func physicalSize(at appURL: URL) -> Int64? { size }
}

private struct StubApplicationBundleSizeProvider: ApplicationBundleSizeProviding {
    let values: [String: Int64]

    func physicalSize(at appURL: URL) -> Int64? {
        values[canonicalPath(appURL)]
    }
}

private final class RecordingApplicationBundleSizeProvider: ApplicationBundleSizeProviding, @unchecked Sendable {
    private let lock = NSLock()
    private let size: Int64
    private var paths: [String] = []

    init(size: Int64) {
        self.size = size
    }

    var requestedPaths: [String] {
        lock.withLock { paths }
    }

    func physicalSize(at appURL: URL) -> Int64? {
        lock.withLock { paths.append(canonicalPath(appURL)) }
        return size
    }
}

private final class CountingCatalogIdentityProvider: FileIdentityProviding, @unchecked Sendable {
    private let lock = NSLock()
    private let delay: TimeInterval
    private var calls = 0

    init(delay: TimeInterval = 0) {
        self.delay = delay
    }

    var callCount: Int { lock.withLock { calls } }

    func exists(at path: String) -> Bool {
        _ = path
        return true
    }

    func identity(at path: String) throws -> FileIdentity {
        _ = path
        lock.withLock { calls += 1 }
        if delay > 0 {
            Thread.sleep(forTimeInterval: delay)
        }
        return FileIdentity(device: 1, inode: 1, kind: .directory)
    }

    func canonicalParent(of path: String) throws -> String {
        (path as NSString).deletingLastPathComponent
    }

    func resolvedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }
}

private final class GatedMetadataIdentityProvider: FileIdentityProviding, @unchecked Sendable {
    private let condition = NSCondition()
    private var calls = 0
    private var firstCallStarted = false
    private var firstCallReleased = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    var callCount: Int { condition.withLock { calls } }

    func exists(at path: String) -> Bool {
        _ = path
        return true
    }

    func identity(at path: String) throws -> FileIdentity {
        _ = path
        condition.lock()
        calls += 1
        let currentCall = calls
        if currentCall == 1 {
            firstCallStarted = true
            let waiters = startWaiters
            startWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            while !firstCallReleased {
                condition.wait()
            }
        }
        condition.unlock()
        return FileIdentity(device: 1, inode: UInt64(currentCall), kind: .directory)
    }

    func waitUntilFirstCallStarts() async {
        await withCheckedContinuation { continuation in
            condition.lock()
            if firstCallStarted {
                condition.unlock()
                continuation.resume()
            } else {
                startWaiters.append(continuation)
                condition.unlock()
            }
        }
    }

    func releaseFirstCall() {
        condition.lock()
        firstCallReleased = true
        condition.broadcast()
        condition.unlock()
    }

    func canonicalParent(of path: String) throws -> String {
        (path as NSString).deletingLastPathComponent
    }

    func resolvedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }
}

private final class ReplacingCatalogCanonicalizer: @unchecked Sendable {
    private let lock = NSLock()
    private let candidate: URL
    private let replacement: URL
    private var replaced = false

    init(candidate: URL, replacement: URL) {
        self.candidate = candidate.standardizedFileURL
        self.replacement = replacement
    }

    func canonicalPath(_ url: URL) -> String {
        lock.withLock {
            if !replaced && url.standardizedFileURL.path == candidate.path {
                replaced = true
                try? FileManager.default.removeItem(at: candidate)
                try? FileManager.default.createSymbolicLink(
                    at: candidate,
                    withDestinationURL: replacement
                )
            }
            return url.resolvingSymlinksInPath().standardizedFileURL.path
        }
    }
}

private final class GatedApplicationBundleSizeProvider: ApplicationBundleSizeProviding, @unchecked Sendable {
    private let condition = NSCondition()
    private let size: Int64
    private var callCount = 0
    private var firstCallStarted = false
    private var firstCallReleased = false
    private var firstCallFinished = false
    private var firstCallObservedCancellation = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var finishWaiters: [CheckedContinuation<Void, Never>] = []

    init(size: Int64) {
        self.size = size
    }

    func physicalSize(at appURL: URL) -> Int64? {
        condition.lock()
        callCount += 1
        guard callCount == 1 else {
            condition.unlock()
            return size
        }

        firstCallStarted = true
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        while !firstCallReleased {
            condition.wait()
        }
        firstCallObservedCancellation = Task.isCancelled
        firstCallFinished = true
        let finishWaiters = finishWaiters
        self.finishWaiters.removeAll()
        condition.unlock()
        for waiter in finishWaiters { waiter.resume() }
        return size
    }

    func waitUntilFirstCallStarts() async {
        await withCheckedContinuation { continuation in
            condition.lock()
            if firstCallStarted {
                condition.unlock()
                continuation.resume()
            } else {
                startWaiters.append(continuation)
                condition.unlock()
            }
        }
    }

    func releaseFirstCall() {
        condition.lock()
        firstCallReleased = true
        condition.broadcast()
        condition.unlock()
    }

    func waitUntilFirstCallFinishes() async {
        await withCheckedContinuation { continuation in
            condition.lock()
            if firstCallFinished {
                condition.unlock()
                continuation.resume()
            } else {
                finishWaiters.append(continuation)
                condition.unlock()
            }
        }
    }

    var firstCallWasCancelled: Bool {
        condition.withLock { firstCallObservedCancellation }
    }

    var totalCallCount: Int {
        condition.withLock { callCount }
    }
}

private final class SecondCallGatedApplicationBundleSizeProvider: ApplicationBundleSizeProviding, @unchecked Sendable {
    private let condition = NSCondition()
    private let size: Int64
    private var callCount = 0
    private var secondCallStarted = false
    private var secondCallReleased = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    init(size: Int64) {
        self.size = size
    }

    func physicalSize(at appURL: URL) -> Int64? {
        condition.lock()
        callCount += 1
        guard callCount == 2 else {
            condition.unlock()
            return size
        }
        secondCallStarted = true
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        while !secondCallReleased {
            condition.wait()
        }
        condition.unlock()
        return size
    }

    func waitUntilSecondCallStarts() async {
        await withCheckedContinuation { continuation in
            condition.lock()
            if secondCallStarted {
                condition.unlock()
                continuation.resume()
            } else {
                startWaiters.append(continuation)
                condition.unlock()
            }
        }
    }

    func releaseSecondCall() {
        condition.lock()
        secondCallReleased = true
        condition.broadcast()
        condition.unlock()
    }

    var totalCallCount: Int {
        condition.withLock { callCount }
    }
}

private final class WeakCatalogReference<Value: AnyObject>: @unchecked Sendable {
    weak var value: Value?
}

private final class CatalogListenerProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var eventCount = 0

    func recordEvent() {
        lock.withLock { eventCount += 1 }
    }
}

private actor CatalogCompletionFlag {
    private var completed = false

    func markCompleted() {
        completed = true
    }

    var isCompleted: Bool { completed }
}

private func waitForCatalogCompletion(
    _ completion: CatalogCompletionFlag,
    attempts: Int = 40
) async -> Bool {
    for _ in 0..<attempts {
        if await completion.isCompleted { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return await completion.isCompleted
}

private func waitForCatalogEventCount(
    _ expectedCount: Int,
    in events: LockedCatalogEvents,
    attempts: Int = 40
) async -> Bool {
    for _ in 0..<attempts {
        if events.values.count >= expectedCount { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return events.values.count >= expectedCount
}

private actor CatalogCountingTraversalSnapshotBuilder: TraversalSnapshotBuilding {
    private let sizes: [String: Int64]
    private let delayNanoseconds: UInt64
    private(set) var builtRoots: [String] = []

    init(sizes: [String: Int64], delayNanoseconds: UInt64 = 0) {
        self.sizes = sizes
        self.delayNanoseconds = delayNanoseconds
    }

    var totalBuildCount: Int { builtRoots.count }

    func build(root: String) async throws -> TraversalSnapshot {
        let root = TraversalRootPlanner.normalized(root)
        builtRoots.append(root)
        if delayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: delayNanoseconds)
        }
        return TraversalSnapshot(
            root: root,
            directories: [
                root: DirectorySizeMeasurement(
                    allocatedBytes: sizes[root] ?? 0,
                    entryCount: 1,
                    completed: true
                ),
            ],
            identities: [:],
            visitedEntryCount: 1
        )
    }
}

private actor FailOnceCatalogTraversalSnapshotBuilder: TraversalSnapshotBuilding {
    private let size: Int64
    private var buildCount = 0

    init(size: Int64) {
        self.size = size
    }

    var totalBuildCount: Int { buildCount }

    func build(root: String) async throws -> TraversalSnapshot {
        buildCount += 1
        if buildCount == 1 {
            throw CancellationError()
        }
        let root = TraversalRootPlanner.normalized(root)
        return TraversalSnapshot(
            root: root,
            directories: [
                root: DirectorySizeMeasurement(
                    allocatedBytes: size,
                    entryCount: 1,
                    completed: true
                ),
            ],
            identities: [:],
            visitedEntryCount: 1
        )
    }
}

private actor RefreshAwareTraversalSnapshotBuilder: TraversalSnapshotBuilding {
    private let size: Int64
    private var buildCount = 0
    private var firstBuildStarted = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    init(size: Int64) {
        self.size = size
    }

    var totalBuildCount: Int { buildCount }

    func waitUntilFirstBuildStarts() async {
        if firstBuildStarted { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func build(root: String) async throws -> TraversalSnapshot {
        buildCount += 1
        if buildCount == 1 {
            firstBuildStarted = true
            let waiters = startWaiters
            startWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            try await Task.sleep(nanoseconds: 60_000_000_000)
        }
        let normalizedRoot = TraversalRootPlanner.normalized(root)
        return TraversalSnapshot(
            root: normalizedRoot,
            directories: [
                normalizedRoot: DirectorySizeMeasurement(
                    allocatedBytes: size,
                    entryCount: 1,
                    completed: true
                ),
            ],
            identities: [:],
            visitedEntryCount: 1
        )
    }
}

private struct CatalogEvent: Equatable {
    let name: String
    let size: Int64
}

private actor SuspendedCatalogReplayRecorder {
    private let suspendsOn: String?
    private var hasSuspended = false
    private var suspension: CheckedContinuation<Void, Never>?
    private var suspensionWaiters: [CheckedContinuation<Void, Never>] = []
    private var receivedNames: [String] = []
    private var receiveWaiters: [(String, CheckedContinuation<Void, Never>)] = []

    init(suspendsOn: String? = nil) {
        self.suspendsOn = suspendsOn
    }

    var names: [String] { receivedNames }

    func receive(_ app: InstalledApp) async {
        if app.name == suspendsOn, !hasSuspended {
            hasSuspended = true
            let waiters = suspensionWaiters
            suspensionWaiters.removeAll()
            waiters.forEach { $0.resume() }
            await withCheckedContinuation { suspension = $0 }
        }
        receivedNames.append(app.name)
        let ready = receiveWaiters.filter { $0.0 == app.name }
        receiveWaiters.removeAll { $0.0 == app.name }
        ready.forEach { $0.1.resume() }
    }

    func waitUntilSuspended() async {
        guard !hasSuspended else { return }
        await withCheckedContinuation { suspensionWaiters.append($0) }
    }

    func waitUntilReceived(_ name: String) async {
        guard !receivedNames.contains(name) else { return }
        await withCheckedContinuation { receiveWaiters.append((name, $0)) }
    }

    func release() {
        suspension?.resume()
        suspension = nil
    }
}

private final class LockedCatalogEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [CatalogEvent] = []

    var values: [CatalogEvent] {
        lock.withLock { storage }
    }

    func append(name: String, size: Int64) {
        lock.withLock {
            storage.append(CatalogEvent(name: name, size: size))
        }
    }
}

private func makeStore(
    roots: [URL],
    sizes: any ApplicationBundleSizeProviding
) -> ApplicationCatalogStore {
    ApplicationCatalogStore(
        roots: roots.map(\.path),
        sizeProvider: sizes,
        traversalBuilder: CatalogCountingTraversalSnapshotBuilder(sizes: [:]),
        identityProvider: StubFileIdentityProvider()
    )
}

private func canonicalPath(_ url: URL) -> String {
    url.resolvingSymlinksInPath().standardizedFileURL.path
}

private func createDirectory(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
}

@discardableResult
private func createApplication(
    named name: String,
    bundleID: String,
    in directory: URL,
    displayName: String? = nil,
    bundleName: String? = nil,
    executableName: String? = nil,
    localizedInfo: [String: String]? = nil
) throws -> URL {
    try createDirectory(directory)
    let app = directory.appendingPathComponent("\(name).app", isDirectory: true)
    let contents = app.appendingPathComponent("Contents", isDirectory: true)
    let resources = contents.appendingPathComponent("Resources", isDirectory: true)
    try createDirectory(resources)

    var plist: [String: Any] = [
        "CFBundleIdentifier": bundleID,
        "CFBundleShortVersionString": "1.0",
    ]
    if let displayName { plist["CFBundleDisplayName"] = displayName }
    if let bundleName { plist["CFBundleName"] = bundleName }
    if let executableName { plist["CFBundleExecutable"] = executableName }
    let plistData = try PropertyListSerialization.data(
        fromPropertyList: plist,
        format: .xml,
        options: 0
    )
    try plistData.write(to: contents.appendingPathComponent("Info.plist"))

    if let localizedInfo {
        let localization = resources.appendingPathComponent("zh-Hans.lproj", isDirectory: true)
        try createDirectory(localization)
        let stringsData = try PropertyListSerialization.data(
            fromPropertyList: localizedInfo,
            format: .xml,
            options: 0
        )
        try stringsData.write(to: localization.appendingPathComponent("InfoPlist.strings"))
    }
    return app
}

private func withCatalogTemporaryDirectory<T>(
    _ body: (URL) async throws -> T
) async throws -> T {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("ApplicationCatalogStoreTests-\(UUID().uuidString)", isDirectory: true)
    try createDirectory(root)
    defer { try? FileManager.default.removeItem(at: root) }
    return try await body(root)
}
