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
