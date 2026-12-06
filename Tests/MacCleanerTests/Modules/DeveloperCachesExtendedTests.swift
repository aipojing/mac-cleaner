import Testing
import Foundation
@testable import MacCleanerCore

@Suite("DeveloperCaches Extended Scanner Tests")
struct DeveloperCachesExtendedTests {

    private func makeDeveloperHome() throws -> TemporaryHome {
        try TemporaryHome.fixture(files: [
            ".npm/cache/fixture.bin": "fixture",
            ".cargo/registry/cache/fixture.bin": "fixture",
            "Library/Caches/org.swift.swiftpm/fixture.bin": "fixture",
        ])
    }

    @Test("npm 尺寸来自共享遍历快照且 roots 不扩大到 home")
    func npmSizeUsesTraversalSnapshot() async throws {
        let home = try TemporaryHome.fixture(files: [
            ".npm/cache.bin": "tiny",
        ])
        defer { home.remove() }

        let npmPath = home.path(".npm")
        let snapshotSize: Int64 = 987_654_321
        let module = DeveloperCachesModule(homeDirectory: home.url, homebrewCellarPaths: [])
        let fallback = ModuleDirectoryFallbackRecorder()
        let store = TraversalSnapshotStore(
            roots: module.directorySizeRoots,
            builder: ModuleSnapshotBuilder(snapshots: [
                npmPath: [npmPath: moduleMeasurement(snapshotSize)],
            ]),
            fallback: fallback
        )

        let result = try await module.scan(context: ScanContext(traversalStore: store))

        #expect(module.directorySizeRoots.contains(npmPath))
        #expect(!module.directorySizeRoots.contains(home.url.path))
        #expect(module.directorySizeRoots.allSatisfy { $0.hasPrefix(home.url.path) })
        #expect(result.items.first { $0.path == npmPath }?.size == snapshotSize)
        #expect(await fallback.requestedPaths.isEmpty)
    }

    @Test("动态开发者缓存只声明实际候选叶子")
    func dynamicRootsExcludeCurrentAndFilteredTrees() async throws {
        let home = try TemporaryHome.fixture(files: [
            ".gradle/caches/8.0/cache.bin": "candidate",
            ".gradle/caches/modules-2/huge.bin": "must-not-be-traversed",
            "go/pkg/mod/cache/download/v1.0.0.zip": "candidate",
            // A3.2：解压后的模块属于模块缓存条目的一部分
            "go/pkg/mod/github.com/huge-module/source.bin": "candidate",
            "Cellar/tool/1.0/old.bin": "candidate",
            "Cellar/tool/2.0/current.bin": "must-not-be-traversed",
        ])
        defer { home.remove() }
        // A3.4：在用版本由 <prefix>/opt/<formula> 链接决定（此处 prefix 为夹具根）
        try FileManager.default.createDirectory(atPath: home.path("opt"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: home.path("opt/tool"), withDestinationPath: "../Cellar/tool/2.0"
        )

        let gradleCandidate = home.path(".gradle/caches/8.0")
        let gradleParent = home.path(".gradle/caches")
        let gradleModules = home.path(".gradle/caches/modules-2")
        let goDownloadCache = home.path("go/pkg/mod/cache")
        let goModuleRepository = home.path("go/pkg/mod")
        let cellar = home.path("Cellar")
        let oldVersion = home.path("Cellar/tool/1.0")
        let currentVersion = home.path("Cellar/tool/2.0")
        let module = DeveloperCachesModule(
            homeDirectory: home.url,
            homebrewCellarPaths: [cellar]
        )

        #expect(module.directorySizeRoots.contains(gradleCandidate))
        #expect(!module.directorySizeRoots.contains(gradleParent))
        #expect(!module.directorySizeRoots.contains(gradleModules))
        // A3.2：Go 条目覆盖整个 ~/go/pkg/mod，不再只取 cache 子目录
        #expect(!module.directorySizeRoots.contains(goDownloadCache))
        #expect(module.directorySizeRoots.contains(goModuleRepository))
        #expect(module.directorySizeRoots.contains(oldVersion))
        #expect(!module.directorySizeRoots.contains(cellar))
        #expect(!module.directorySizeRoots.contains(currentVersion))

        let fallback = ModuleDirectoryFallbackRecorder()
        let store = TraversalSnapshotStore(
            roots: module.directorySizeRoots,
            builder: ModuleSnapshotBuilder(snapshots: [
                gradleCandidate: [gradleCandidate: moduleMeasurement(10)],
                goModuleRepository: [goModuleRepository: moduleMeasurement(20)],
                oldVersion: [oldVersion: moduleMeasurement(30)],
            ]),
            fallback: fallback
        )
        let result = try await module.scan(context: ScanContext(traversalStore: store))

        #expect(result.items.first { $0.path == gradleCandidate }?.size == 10)
        #expect(result.items.first { $0.path == goModuleRepository }?.size == 20)
        #expect(result.items.first { $0.path == oldVersion }?.size == 30)
        #expect(await fallback.requestedPaths.isEmpty)
    }

    @Test("Module description includes new tools")
    func descriptionIncludesNewTools() {
        let module = DeveloperCachesModule()
        let desc = module.description
        #expect(desc.contains("Cargo"))
        #expect(desc.contains("Go"))
        #expect(desc.contains("pip"))
        #expect(desc.contains("SwiftPM"))
        #expect(desc.contains("Homebrew"))
    }

    @Test("Scan produces items with correct subcategories for new tools")
    func scanProducesCorrectSubcategories() async throws {
        let home = try makeDeveloperHome()
        defer { home.remove() }
        let module = DeveloperCachesModule(homeDirectory: home.url, homebrewCellarPaths: [])
        let result = try await module.scan(context: moduleScanContext(for: module))

        let subcategories = Set(result.items.compactMap(\.subcategory))
        // At minimum, some of these should be present on a dev machine
        let allKnown: Set<String> = [
            "gradle", "maven", "npm", "yarn", "pnpm", "cocoapods", "pub",
            "homebrew", "cargo", "go", "pip", "swiftpm",
        ]
        // Every subcategory produced should be in our known set
        for subcat in subcategories {
            #expect(allKnown.contains(subcat), "Unknown subcategory: \(subcat)")
        }
    }

    @Test("All scanned items have valid absolute paths")
    func allItemsHaveAbsolutePaths() async throws {
        let home = try makeDeveloperHome()
        defer { home.remove() }
        let module = DeveloperCachesModule(homeDirectory: home.url, homebrewCellarPaths: [])
        let result = try await module.scan(context: moduleScanContext(for: module))
        for item in result.items {
            #expect(item.path.hasPrefix("/"), "Non-absolute path: \(item.path)")
        }
    }

    @Test("All scanned items have positive sizes")
    func allItemsHavePositiveSizes() async throws {
        let home = try makeDeveloperHome()
        defer { home.remove() }
        let module = DeveloperCachesModule(homeDirectory: home.url, homebrewCellarPaths: [])
        let result = try await module.scan(context: moduleScanContext(for: module))
        for item in result.items {
            #expect(item.size > 0, "Zero-size item: \(item.displayName)")
        }
    }

    @Test("All scanned items carry developer cache evidence tags")
    func allItemsHaveEvidenceTags() async throws {
        let home = try makeDeveloperHome()
        defer { home.remove() }
        let module = DeveloperCachesModule(homeDirectory: home.url, homebrewCellarPaths: [])
        let result = try await module.scan(context: moduleScanContext(for: module))
        for item in result.items {
            #expect(item.evidenceTags.contains("cache"), "Missing cache tag: \(item.displayName)")
            #expect(item.evidenceTags.contains("developer-tool"),
                    "Missing developer-tool tag: \(item.displayName)")
        }
    }
}
