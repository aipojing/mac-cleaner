import Foundation
import Testing
@testable import MacCleanerCore

@Suite("Application caches catalog association")
struct ApplicationCachesCatalogTests {
    @Test("归属优先级使用精确 bundle、名称、可执行名与 vendor/product 边界")
    func associationPriorityUsesBoundedEvidence() {
        let bundle = cacheApp(
            name: "Bundle App",
            executableName: "BundleExec",
            bundleID: "com.acme.bundle",
            path: "/Applications/Bundle.app"
        )
        let named = cacheApp(
            name: "Named App",
            executableName: "NamedExec",
            bundleID: "com.other.named",
            path: "/Applications/Named.app"
        )
        let boundary = cacheApp(
            name: "Photo Studio",
            executableName: "PhotoStudio",
            bundleID: "com.vendor.product",
            path: "/Applications/Photo.app"
        )
        let resolver = ApplicationCacheAssociationResolver(
            catalog: InstalledApplicationCatalog(applications: [bundle, named, boundary])
        )

        #expect(resolver.resolve(cacheName: "COM.ACME.BUNDLE") == .installed(
            bundle.catalogKey,
            evidence: "association-bundle-id"
        ))
        #expect(resolver.resolve(cacheName: " named app ") == .installed(
            named.catalogKey,
            evidence: "association-name"
        ))
        #expect(resolver.resolve(cacheName: "NamedExec") == .installed(
            named.catalogKey,
            evidence: "association-executable"
        ))
        #expect(resolver.resolve(cacheName: "vendor.product.worker") == .installed(
            boundary.catalogKey,
            evidence: "association-vendor-product"
        ))
        #expect(resolver.resolve(cacheName: "vendorproductworker") == .unknown)
        #expect(resolver.resolve(cacheName: "pro") == .unknown)
    }

    @Test("vendor product 只接受有序相邻 Unicode 组件并允许重复 token")
    func vendorProductRequiresOrderedAdjacentComponents() {
        let bounded = cacheApp(
            name: "Bounded",
            executableName: "Bounded",
            bundleID: "com.vendor.product",
            path: "/Applications/Bounded.app"
        )
        let unicode = cacheApp(
            name: "Unicode",
            executableName: "Unicode",
            bundleID: "com.供应商.产品",
            path: "/Applications/Unicode.app"
        )
        let repeated = cacheApp(
            name: "Repeated",
            executableName: "Repeated",
            bundleID: "com.echo.echo",
            path: "/Applications/Repeated.app"
        )
        let resolver = ApplicationCacheAssociationResolver(catalog: InstalledApplicationCatalog(
            applications: [bounded, unicode, repeated]
        ))

        #expect(resolver.resolve(cacheName: "vendor.product.worker") == .installed(
            bounded.catalogKey,
            evidence: "association-vendor-product"
        ))
        #expect(resolver.resolve(cacheName: "product.vendor.worker") == .unknown)
        #expect(resolver.resolve(cacheName: "vendor.bridge.product") == .unknown)
        #expect(resolver.resolve(cacheName: "供应商.产品.工作") == .installed(
            unicode.catalogKey,
            evidence: "association-vendor-product"
        ))
        #expect(resolver.resolve(cacheName: "产品.供应商.工作") == .unknown)
        #expect(resolver.resolve(cacheName: "echo.echo.worker") == .installed(
            repeated.catalogKey,
            evidence: "association-vendor-product"
        ))
    }

    @Test("Unicode 与大小写规范化固定且不受当前 locale 影响")
    func normalizationIsStable() {
        let app = cacheApp(
            name: "Caf\u{00E9} Reader",
            executableName: "Caf\u{00E9}Exec",
            bundleID: "com.example.cafe",
            path: "/Applications/Cafe.app"
        )
        let resolver = ApplicationCacheAssociationResolver(
            catalog: InstalledApplicationCatalog(applications: [app])
        )

        #expect(resolver.resolve(cacheName: "CAFE\u{0301} READER") == .installed(
            app.catalogKey,
            evidence: "association-name"
        ))
    }

    @Test("同一证据命中多个安装或同名应用时返回 shared 而不任意归属")
    func ambiguousEvidenceIsShared() {
        let duplicateA = cacheApp(
            name: "Duplicate A",
            executableName: "DuplicateA",
            bundleID: "com.example.duplicate",
            path: "/Applications/Duplicate.app"
        )
        let duplicateB = cacheApp(
            name: "Duplicate B",
            executableName: "DuplicateB",
            bundleID: "com.example.duplicate",
            path: "/Applications/Utilities/Duplicate.app"
        )
        let sameNameA = cacheApp(
            name: "Shared Name",
            executableName: "One",
            bundleID: "com.one.app",
            path: "/Applications/One.app"
        )
        let sameNameB = cacheApp(
            name: "Shared Name",
            executableName: "Two",
            bundleID: "com.two.app",
            path: "/Applications/Two.app"
        )
        let resolver = ApplicationCacheAssociationResolver(catalog: InstalledApplicationCatalog(
            applications: [duplicateA, duplicateB, sameNameA, sameNameB]
        ))

        #expect(resolver.resolve(cacheName: "com.example.duplicate") == .shared(
            Set([duplicateA.catalogKey, duplicateB.catalogKey]),
            evidence: "association-bundle-id"
        ))
        #expect(resolver.resolve(cacheName: "shared name") == .shared(
            Set([sameNameA.catalogKey, sameNameB.catalogKey]),
            evidence: "association-name"
        ))
    }

    @Test("显示名与可执行名同级冲突时合并为 shared")
    func nameAndExecutableConflictIsShared() {
        let named = cacheApp(
            name: "Collision",
            executableName: "NamedExecutable",
            bundleID: "com.example.named",
            path: "/Applications/Named.app"
        )
        let executable = cacheApp(
            name: "Executable App",
            executableName: "Collision",
            bundleID: "com.example.executable",
            path: "/Applications/Executable.app"
        )
        let resolver = ApplicationCacheAssociationResolver(
            catalog: InstalledApplicationCatalog(applications: [named, executable])
        )

        #expect(resolver.resolve(cacheName: "collision") == .shared(
            Set([named.catalogKey, executable.catalogKey]),
            evidence: "association-name-or-executable"
        ))
    }

    @Test("com.apple 命名空间始终标为系统管理且不被同名应用抢占")
    func appleNamespaceIsAlwaysSystemManaged() {
        let misleading = cacheApp(
            name: "com.apple.CloudKit",
            executableName: "com.apple.CloudKit",
            bundleID: "com.example.misleading",
            path: "/Applications/Misleading.app"
        )
        let resolver = ApplicationCacheAssociationResolver(
            catalog: InstalledApplicationCatalog(applications: [misleading])
        )

        #expect(resolver.resolve(cacheName: "com.apple.CloudKit") == .systemManaged(
            evidence: "association-system-prefix"
        ))
    }

    @Test("批量解析只索引 catalog 一次并对缓存做有界字典查找")
    func batchResolutionUsesLinearLookupWork() {
        let apps = (0..<200).map { index in
            cacheApp(
                name: "Application \(index)",
                executableName: "Executable\(index)",
                bundleID: "com.vendor\(index).product\(index)",
                path: "/Applications/App\(index).app"
            )
        }
        let resolver = ApplicationCacheAssociationResolver(
            catalog: InstalledApplicationCatalog(applications: apps)
        )
        let cacheNames = (0..<5_000).map { index in
            let appIndex = index % apps.count
            return index.isMultiple(of: 2)
                ? "vendor\(appIndex).product\(appIndex).worker"
                : "product\(appIndex).vendor\(appIndex).worker"
        }

        let batch = resolver.resolve(cacheNames: cacheNames)

        #expect(batch.ownerships.count == 5_000)
        #expect(batch.metrics.indexedApplicationCount == 200)
        #expect(batch.metrics.resolvedCacheCount == 5_000)
        #expect(batch.metrics.dictionaryLookupCount <= 35_000)
        #expect(batch.ownerships.enumerated().allSatisfy { index, ownership in
            index.isMultiple(of: 2) ? ownership != .unknown : ownership == .unknown
        })
    }

    @Test("扫描保留低于50MiB、未知和系统缓存并且超过30项不截断")
    func scanKeepsAllDirectCacheDirectories() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let applicationsRoot = home.url.appendingPathComponent("Applications", isDirectory: true)
        let cachesRoot = home.url.appendingPathComponent("Library/Caches", isDirectory: true)
        try FileManager.default.createDirectory(at: applicationsRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cachesRoot, withIntermediateDirectories: true)
        _ = try makeCacheApplication(
            named: "Fixture Browser",
            executableName: "FixtureBrowser",
            bundleID: "com.example.browser",
            in: applicationsRoot
        )

        let names = ["com.example.browser", "com.apple.CloudKit", "unknown.fixture"]
            + (0..<31).map { "extra-cache-\($0)" }
        var measurements: [String: DirectorySizeMeasurement] = [:]
        for (index, name) in names.enumerated() {
            let directory = cachesRoot.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            measurements[directory.path] = DirectorySizeMeasurement(
                allocatedBytes: Int64(index + 1) * 1_024,
                entryCount: 1,
                completed: true
            )
        }

        let catalogStore = ApplicationCatalogStore(
            roots: [applicationsRoot.path],
            sizeProvider: FixedCacheApplicationSizeProvider()
        )
        let snapshotBuilder = CacheDirectorySnapshotBuilder(
            root: cachesRoot.path,
            measurements: measurements
        )
        let module = ApplicationCachesModule(
            catalogStore: catalogStore,
            homeDirectory: home.url
        )
        let context = ScanContext(traversalStore: TraversalSnapshotStore(
            roots: [cachesRoot.path],
            builder: snapshotBuilder,
            fallback: CacheDirectoryFallbackRecorder()
        ))

        let result = try await module.scan(context: context)

        #expect(module.directorySizeRoots == [cachesRoot.path])
        #expect(result.items.count == names.count)
        let installedPath = cachesRoot.appendingPathComponent("com.example.browser").path
        let unknownPath = cachesRoot.appendingPathComponent("unknown.fixture").path
        let systemPath = cachesRoot.appendingPathComponent("com.apple.CloudKit").path
        let installedItem = result.items.first { $0.path == installedPath }
        let unknownItem = result.items.first { $0.path == unknownPath }
        let systemItem = result.items.first { $0.path == systemPath }
        #expect(installedItem?.displayName == "Fixture Browser")
        #expect(installedItem?.size == 1_024)
        #expect(installedItem?.evidenceTags.contains("association-bundle-id") == true)
        #expect(unknownItem?.displayName == "unknown.fixture")
        #expect(unknownItem?.evidenceTags.contains("unknown") == true)
        #expect(systemItem?.displayName.contains("系统管理") == true)
        #expect(systemItem?.evidenceTags.contains("system-managed") == true)
    }

    @Test("应用缓存扫描只取 catalog 元数据且不测量应用 bundle")
    func scanUsesMetadataOnlyApplicationCatalog() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let applicationsRoot = home.url.appendingPathComponent("Applications", isDirectory: true)
        let cachesRoot = home.url.appendingPathComponent("Library/Caches", isDirectory: true)
        let cache = cachesRoot.appendingPathComponent("com.example.fast", isDirectory: true)
        try FileManager.default.createDirectory(at: applicationsRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        _ = try makeCacheApplication(
            named: "Fast",
            executableName: "Fast",
            bundleID: "com.example.fast",
            in: applicationsRoot
        )
        let sizes = RecordingCacheApplicationSizeProvider()
        let bundleTraversals = UnexpectedApplicationBundleTraversalBuilder()
        let catalogStore = ApplicationCatalogStore(
            roots: [applicationsRoot.path],
            sizeProvider: sizes,
            traversalBuilder: bundleTraversals,
            identityProvider: POSIXFileIdentityProvider()
        )
        let cacheTraversal = CacheDirectorySnapshotBuilder(
            root: cachesRoot.path,
            measurements: [
                cache.path: DirectorySizeMeasurement(
                    allocatedBytes: 1_024,
                    entryCount: 1,
                    completed: true
                ),
            ]
        )
        let module = ApplicationCachesModule(
            catalogStore: catalogStore,
            homeDirectory: home.url
        )

        let result = try await module.scan(context: ScanContext(
            traversalStore: TraversalSnapshotStore(
                roots: [cachesRoot.path],
                builder: cacheTraversal,
                fallback: CacheDirectoryFallbackRecorder()
            )
        ))

        #expect(result.items.first?.evidenceTags.contains("installed-application") == true)
        #expect(sizes.callCount == 0)
        #expect(await bundleTraversals.buildCount == 0)
    }

    @Test("缺失或不完整测量保留为零并标记事实")
    func incompleteMeasurementsRemainVisibleAtZero() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let applicationsRoot = home.url.appendingPathComponent("Applications", isDirectory: true)
        let cachesRoot = home.url.appendingPathComponent("Library/Caches", isDirectory: true)
        let cache = cachesRoot.appendingPathComponent("unknown.incomplete", isDirectory: true)
        try FileManager.default.createDirectory(at: applicationsRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let catalogStore = ApplicationCatalogStore(
            roots: [applicationsRoot.path],
            sizeProvider: FixedCacheApplicationSizeProvider()
        )
        let builder = CacheDirectorySnapshotBuilder(
            root: cachesRoot.path,
            measurements: [
                cache.path: DirectorySizeMeasurement(
                    allocatedBytes: 999,
                    entryCount: 1,
                    completed: false
                ),
            ]
        )
        let module = ApplicationCachesModule(catalogStore: catalogStore, homeDirectory: home.url)

        let result = try await module.scan(context: ScanContext(
            traversalStore: TraversalSnapshotStore(
                roots: [cachesRoot.path],
                builder: builder,
                fallback: CacheDirectoryFallbackRecorder()
            )
        ))

        #expect(result.items.count == 1)
        #expect(result.items.first?.size == 0)
        #expect(result.items.first?.allocatedSize == 0)
        #expect(result.items.first?.evidenceTags.contains("size-incomplete") == true)
        #expect(result.items.first?.fileIdentity != nil)
    }

    @Test("缓存根内符号链接不会把根外目标作为候选或遍历根")
    func symlinkTargetOutsideCacheRootIsNotScanned() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let applicationsRoot = home.url.appendingPathComponent("Applications", isDirectory: true)
        let cachesRoot = home.url.appendingPathComponent("Library/Caches", isDirectory: true)
        let outside = home.url.appendingPathComponent("outside", isDirectory: true)
        let link = cachesRoot.appendingPathComponent("linked-cache")
        try FileManager.default.createDirectory(at: applicationsRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cachesRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let catalogStore = ApplicationCatalogStore(
            roots: [applicationsRoot.path],
            sizeProvider: FixedCacheApplicationSizeProvider()
        )
        let builder = CacheDirectorySnapshotBuilder(root: cachesRoot.path, measurements: [:])
        let module = ApplicationCachesModule(catalogStore: catalogStore, homeDirectory: home.url)

        let result = try await module.scan(context: ScanContext(
            traversalStore: TraversalSnapshotStore(
                roots: [cachesRoot.path],
                builder: builder,
                fallback: CacheDirectoryFallbackRecorder()
            )
        ))

        #expect(result.items.isEmpty)
        #expect(await builder.builtRoots.allSatisfy { $0 == cachesRoot.path })
        #expect(!module.directorySizeRoots.contains(outside.path))
    }

    @Test("缓存根本身为符号链接时不跟随到根外")
    func symlinkedCacheRootIsNotScanned() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let applicationsRoot = home.url.appendingPathComponent("Applications", isDirectory: true)
        let library = home.url.appendingPathComponent("Library", isDirectory: true)
        let cachesRoot = library.appendingPathComponent("Caches", isDirectory: true)
        let outside = home.url.appendingPathComponent("outside", isDirectory: true)
        let outsideCache = outside.appendingPathComponent("must-not-scan", isDirectory: true)
        try FileManager.default.createDirectory(at: applicationsRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideCache, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: cachesRoot, withDestinationURL: outside)
        let module = ApplicationCachesModule(
            catalogStore: ApplicationCatalogStore(
                roots: [applicationsRoot.path],
                sizeProvider: FixedCacheApplicationSizeProvider()
            ),
            homeDirectory: home.url
        )
        let fallback = CacheDirectoryFallbackRecorder()
        let builder = CacheDirectorySnapshotBuilder(root: cachesRoot.path, measurements: [:])

        let result = try await module.scan(context: ScanContext(
            traversalStore: TraversalSnapshotStore(
                roots: [],
                builder: builder,
                fallback: fallback
            )
        ))

        #expect(!module.isAvailable())
        #expect(result.items.isEmpty)
        #expect(await fallback.requestedPaths.isEmpty)
    }
}

private func cacheApp(
    name: String,
    executableName: String?,
    bundleID: String,
    path: String
) -> InstalledApp {
    let tokens = InstalledApp.vendorProductTokens(bundleIdentifier: bundleID)
    return InstalledApp(
        catalogKey: ApplicationCatalogKey(bundleIdentifier: bundleID, canonicalPath: path),
        name: name,
        executableName: executableName,
        bundleID: bundleID,
        version: "1.0",
        path: path,
        bundleSize: 1,
        iconPath: nil,
        vendorToken: tokens.vendor,
        productToken: tokens.product,
        fileIdentity: nil
    )
}

private func makeCacheApplication(
    named name: String,
    executableName: String,
    bundleID: String,
    in root: URL
) throws -> URL {
    let app = root.appendingPathComponent("\(name).app", isDirectory: true)
    let contents = app.appendingPathComponent("Contents", isDirectory: true)
    try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
    let plist: [String: Any] = [
        "CFBundleIdentifier": bundleID,
        "CFBundleDisplayName": name,
        "CFBundleExecutable": executableName,
        "CFBundleShortVersionString": "1.0",
    ]
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try data.write(to: contents.appendingPathComponent("Info.plist"))
    return app
}

private struct FixedCacheApplicationSizeProvider: ApplicationBundleSizeProviding {
    func physicalSize(at appURL: URL) -> Int64? {
        _ = appURL
        return 1
    }
}

private final class RecordingCacheApplicationSizeProvider: ApplicationBundleSizeProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0

    var callCount: Int { lock.withLock { calls } }

    func physicalSize(at appURL: URL) -> Int64? {
        _ = appURL
        lock.withLock { calls += 1 }
        return nil
    }
}

private actor UnexpectedApplicationBundleTraversalBuilder: TraversalSnapshotBuilding {
    private(set) var buildCount = 0

    func build(root: String) async throws -> TraversalSnapshot {
        buildCount += 1
        throw CocoaError(.fileReadUnknown)
    }
}

private actor CacheDirectorySnapshotBuilder: TraversalSnapshotBuilding {
    private let root: String
    private let measurements: [String: DirectorySizeMeasurement]
    private(set) var builtRoots: [String] = []

    init(root: String, measurements: [String: DirectorySizeMeasurement]) {
        self.root = root
        self.measurements = measurements
    }

    func build(root: String) async throws -> TraversalSnapshot {
        builtRoots.append(root)
        return TraversalSnapshot(
            root: self.root,
            directories: measurements.merging([
                self.root: DirectorySizeMeasurement(
                    allocatedBytes: measurements.values.reduce(0) { $0 + $1.allocatedBytes },
                    entryCount: measurements.count,
                    completed: measurements.values.allSatisfy(\.completed)
                ),
            ], uniquingKeysWith: { current, _ in current }),
            identities: [:],
            visitedEntryCount: measurements.count
        )
    }
}

private actor CacheDirectoryFallbackRecorder: DirectorySizeMeasuring {
    private(set) var requestedPaths: [String] = []

    func directorySizeAsync(at path: String) async -> Int64 {
        requestedPaths.append(path)
        return 0
    }
}
