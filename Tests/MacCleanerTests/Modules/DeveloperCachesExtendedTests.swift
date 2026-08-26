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
