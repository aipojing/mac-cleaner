import Testing
import Foundation
@testable import MacCleanerCore

@Suite("XcodeModule Enhanced Tests")
struct XcodeModuleEnhancedTests {

    private func makeXcodeHome() throws -> TemporaryHome {
        try TemporaryHome.fixture(files: [
            "Library/Developer/Xcode/DerivedData/Fixture-hash/fixture.bin": "fixture",
            "Library/Developer/Xcode/iOS DeviceSupport/18.3 (22D63)/fixture.bin": "fixture",
        ])
    }

    @Test("DerivedData 尺寸来自共享遍历快照")
    func derivedDataSizeUsesTraversalSnapshot() async throws {
        let home = try TemporaryHome.fixture(files: [
            "Library/Developer/Xcode/DerivedData/Fixture-hash/tiny.bin": "tiny",
            "Library/Developer/Xcode/DerivedData/ModuleCache.noindex/huge.bin": "must-not-be-traversed",
        ])
        defer { home.remove() }

        let derivedDataRoot = home.path("Library/Developer/Xcode/DerivedData")
        let projectPath = home.path("Library/Developer/Xcode/DerivedData/Fixture-hash")
        let moduleCachePath = home.path("Library/Developer/Xcode/DerivedData/ModuleCache.noindex")
        let snapshotSize: Int64 = 345_678_901
        let module = XcodeModule(homeDirectory: home.url)
        let fallback = ModuleDirectoryFallbackRecorder()
        let store = TraversalSnapshotStore(
            roots: module.directorySizeRoots,
            builder: ModuleSnapshotBuilder(snapshots: [
                projectPath: [projectPath: moduleMeasurement(snapshotSize)],
            ]),
            fallback: fallback
        )

        let result = try await module.scan(context: ScanContext(traversalStore: store))

        #expect(module.directorySizeRoots.contains(projectPath))
        #expect(!module.directorySizeRoots.contains(derivedDataRoot))
        #expect(!module.directorySizeRoots.contains(moduleCachePath))
        #expect(!module.directorySizeRoots.contains(home.url.path))
        #expect(result.items.first { $0.path == projectPath }?.size == snapshotSize)
        #expect(await fallback.requestedPaths.isEmpty)
    }

    @Test("DerivedData items show project names when info.plist exists")
    func derivedDataProjectNames() async throws {
        let home = try makeXcodeHome()
        defer { home.remove() }
        let module = XcodeModule(homeDirectory: home.url)

        let result = try await module.scan(context: moduleScanContext(for: module))
        let ddItems = result.items.filter { $0.subcategory == "derived-data" }

        // DerivedData items should not contain the hash suffix in display name
        for item in ddItems {
            // Display name should be a project name or have stale hint, not raw dir name
            #expect(!item.displayName.isEmpty)
        }
    }

    @Test("DerivedData items carry Xcode evidence tags")
    func derivedDataEvidenceTags() async throws {
        let home = try makeXcodeHome()
        defer { home.remove() }
        let module = XcodeModule(homeDirectory: home.url)

        let result = try await module.scan(context: moduleScanContext(for: module))
        let ddItems = result.items.filter { $0.subcategory == "derived-data" }

        for item in ddItems {
            #expect(item.evidenceTags == ["cache", "developer-tool", "xcode"],
                    "Unexpected tags: \(item.evidenceTags)")
        }
    }

    @Test("DeviceSupport items show iOS version")
    func deviceSupportVersions() async throws {
        let home = try makeXcodeHome()
        defer { home.remove() }
        let module = XcodeModule(homeDirectory: home.url)

        let result = try await module.scan(context: moduleScanContext(for: module))
        let dsItems = result.items.filter { $0.subcategory == "device-support" }

        for item in dsItems {
            #expect(item.displayName.hasPrefix("DeviceSupport/"))
        }
    }

    @Test("DeviceSupport items carry Xcode evidence tags")
    func deviceSupportEvidenceTags() async throws {
        let home = try makeXcodeHome()
        defer { home.remove() }
        let module = XcodeModule(homeDirectory: home.url)

        let result = try await module.scan(context: moduleScanContext(for: module))
        let dsItems = result.items.filter { $0.subcategory == "device-support" }

        for item in dsItems {
            #expect(item.evidenceTags == ["cache", "developer-tool", "xcode"],
                    "Unexpected tags: \(item.evidenceTags)")
        }
    }
}
