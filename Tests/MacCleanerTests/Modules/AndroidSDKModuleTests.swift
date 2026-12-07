import Foundation
import Testing
@testable import MacCleanerCore

@Suite("AndroidSDKModule Tests")
struct AndroidSDKModuleTests {

    private func makeAndroidHome() throws -> TemporaryHome {
        try TemporaryHome.fixture(files: [
            "Library/Android/sdk/platforms/android-35/platform.bin": "platform",
            "Library/Android/sdk/ndk/26.1.0/ndk.bin": "ndk",
            ".android/cache/cache.bin": "cache",
        ])
    }

    private func fixtureModule(home: TemporaryHome) -> AndroidSDKModule {
        AndroidSDKModule(homeDirectory: home.url, environment: [:])
    }

    @Test("platform 尺寸来自共享遍历快照")
    func platformSizeUsesTraversalSnapshot() async throws {
        let home = try TemporaryHome.fixture(files: [
            "Library/Android/sdk/platforms/android-35/tiny.bin": "tiny",
        ])
        defer { home.remove() }

        let platformsRoot = home.path("Library/Android/sdk/platforms")
        let platformPath = home.path("Library/Android/sdk/platforms/android-35")
        let snapshotSize: Int64 = 456_789_012
        let module = AndroidSDKModule(homeDirectory: home.url, environment: [:])
        let fallback = ModuleDirectoryFallbackRecorder()
        let store = TraversalSnapshotStore(
            roots: module.directorySizeRoots,
            builder: ModuleSnapshotBuilder(snapshots: [
                platformsRoot: [platformPath: moduleMeasurement(snapshotSize)],
            ]),
            fallback: fallback
        )

        let result = try await module.scan(context: ScanContext(traversalStore: store))

        #expect(module.directorySizeRoots.contains(platformsRoot))
        #expect(!module.directorySizeRoots.contains(home.url.path))
        #expect(result.items.first { $0.path == platformPath }?.size == snapshotSize)
        #expect(await fallback.requestedPaths.isEmpty)
    }

    // MARK: - SDKVersion Parsing

    @Test("Parses valid SDK version strings")
    func parsesValidVersions() {
        let v1 = SDKVersion("35.0.0")
        #expect(v1 != nil)
        #expect(v1?.components == [35, 0, 0])

        let v2 = SDKVersion("3.22.1")
        #expect(v2 != nil)
        #expect(v2?.components == [3, 22, 1])

        let v3 = SDKVersion("21.0.6113669")
        #expect(v3 != nil)
        #expect(v3?.components == [21, 0, 6113669])
    }

    @Test("Returns nil for invalid version strings")
    func rejectsInvalidVersions() {
        #expect(SDKVersion("") == nil)
        #expect(SDKVersion("abc") == nil)
        #expect(SDKVersion("not-a-version") == nil)
    }

    @Test("Compares SDK versions correctly")
    func comparesVersions() {
        let v35 = SDKVersion("35.0.0")!
        let v34 = SDKVersion("34.0.0")!
        let v30 = SDKVersion("30.0.3")!
        let v302 = SDKVersion("30.0.2")!

        #expect(v35 > v34)
        #expect(v34 > v30)
        #expect(v30 > v302)
        #expect(v302 < v35)
    }

    @Test("Handles different component counts in version comparison")
    func comparesDifferentLengthVersions() {
        let v3221 = SDKVersion("3.22.1")!
        let v36 = SDKVersion("3.6.4111459")!

        // 3.22.1 > 3.6.x because 22 > 6
        #expect(v3221 > v36)
    }

    @Test("Equal versions compare correctly")
    func equalVersions() {
        let v1 = SDKVersion("35.0.0")!
        let v2 = SDKVersion("35.0.0")!
        #expect(v1 == v2)
        #expect(!(v1 < v2))
        #expect(!(v1 > v2))
    }

    // MARK: - API Level Parsing

    @Test("Parses API level from android-XX format")
    func parsesAPILevel() {
        #expect(AndroidSDKModule.parseAPILevel(from: "android-35") == 35)
        #expect(AndroidSDKModule.parseAPILevel(from: "android-21") == 21)
        #expect(AndroidSDKModule.parseAPILevel(from: "android-36") == 36)
    }

    @Test("Returns nil for invalid API level strings")
    func rejectsInvalidAPILevel() {
        #expect(AndroidSDKModule.parseAPILevel(from: "ios-18") == nil)
        #expect(AndroidSDKModule.parseAPILevel(from: "android-abc") == nil)
        #expect(AndroidSDKModule.parseAPILevel(from: "") == nil)
        #expect(AndroidSDKModule.parseAPILevel(from: "not-a-number") == nil)
    }

    // MARK: - Module Identity

    @Test("Module has correct identifier and display name")
    func moduleIdentity() {
        let module = AndroidSDKModule()
        #expect(module.identifier == .androidSDK)
        #expect(module.displayName == "Android SDK")
    }

    // MARK: - Integration: Isolated Fixture

    @Test("Scan returns items when Android SDK is present")
    func scanFindsRealSDK() async throws {
        let home = try makeAndroidHome()
        defer { home.remove() }
        let module = fixtureModule(home: home)

        let result = try await module.scan(context: moduleScanContext(for: module))
        #expect(result.module == .androidSDK)
        // Should find at least some items on a machine with Android SDK
        #expect(!result.items.isEmpty)
    }

    @Test("Scan items have valid fields")
    func scanItemsAreValid() async throws {
        let home = try makeAndroidHome()
        defer { home.remove() }
        let module = fixtureModule(home: home)

        let result = try await module.scan(context: moduleScanContext(for: module))
        for item in result.items {
            #expect(item.category == .androidSDK)
            #expect(!item.path.isEmpty)
            #expect(!item.displayName.isEmpty)
            #expect(item.size > 0)
            #expect(item.subcategory != nil)
        }
    }

    @Test("SDK items carry Android evidence tags without version judgment")
    func sdkEvidenceTags() async throws {
        let home = try makeAndroidHome()
        defer { home.remove() }
        let module = fixtureModule(home: home)

        let result = try await module.scan(context: moduleScanContext(for: module))

        for item in result.items {
            #expect(item.evidenceTags.contains("developer-tool"),
                    "Missing developer-tool tag: \(item.displayName)")
            #expect(item.evidenceTags.contains("android"),
                    "Missing android tag: \(item.displayName)")
        }
    }

    @Test("SDK root discovery finds the Android SDK directory")
    func sdkRootDiscovery() throws {
        let home = try makeAndroidHome()
        defer { home.remove() }
        let module = fixtureModule(home: home)
        let root = module.findSDKRoot()

        #expect(root == home.path("Library/Android/sdk"))
    }

    @Test("Clean method returns report with correct module identifier")
    func cleanReturnsCorrectModule() async throws {
        let module = AndroidSDKModule()
        let report = try await module.clean(items: [], dryRun: true)
        #expect(report.module == .androidSDK)
        #expect(report.dryRun == true)
    }

    @Test("NDK items are found when ndk directory exists")
    func ndkItemsFound() async throws {
        let home = try makeAndroidHome()
        defer { home.remove() }
        let module = fixtureModule(home: home)

        let result = try await module.scan(context: moduleScanContext(for: module))
        let ndkItems = result.items.filter { $0.subcategory == "ndk" }

        #expect(!ndkItems.isEmpty)
        for item in ndkItems {
            #expect(item.displayName.hasPrefix("NDK"))
        }
    }
}
