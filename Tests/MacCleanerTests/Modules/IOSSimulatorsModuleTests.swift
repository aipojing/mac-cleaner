import Testing
import Foundation
@testable import MacCleanerCore

@Suite("IOSSimulatorsModule Tests")
struct IOSSimulatorsModuleTests {

    /// 注册空 runtime 响应（防止 runtime 扫描影响 device 测试）
    private func registerEmptyRuntimeResponses(_ mock: MockShellExecutor) {
        mock.setResponse(for: "xcrun simctl runtime list -j", stdout: "[]")
        mock.setResponse(for: "xcrun simctl list runtimes -j", stdout: "{\"runtimes\":[]}")
    }

    @Test("Parses simulator devices and groups by runtime")
    func parsesSimulatorJSON() async throws {
        let mock = MockShellExecutor()
        let json = """
        {
          "devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-18-5": [
              {"name": "iPhone 16 Pro", "udid": "AAA-111", "state": "Shutdown", "isAvailable": true, "dataPathSize": 104857600}
            ],
            "com.apple.CoreSimulator.SimRuntime.iOS-17-5": [
              {"name": "iPhone 15", "udid": "BBB-222", "state": "Shutdown", "isAvailable": true, "dataPathSize": 209715200}
            ]
          }
        }
        """
        mock.setResponse(for: "xcrun simctl list devices -j", stdout: json)
        registerEmptyRuntimeResponses(mock)

        let module = IOSSimulatorsModule(shell: mock)
        let result = try await module.scan(context: ScanContext())

        // 应该有设备项（不含 runtime 因为注册了空响应）
        let deviceItems = result.items.filter { ($0.subcategory ?? "").hasPrefix("devices:") }
        #expect(deviceItems.count == 2)

        let latest = deviceItems.first { $0.displayName.contains("18.5") }
        #expect(latest?.evidenceTags.contains("simulator") == true)

        let older = deviceItems.first { $0.displayName.contains("17.5") }
        #expect(older?.evidenceTags.contains("device-data") == true)
    }

    @Test("缺少 dataPathSize 时使用共享遍历快照")
    func missingDeviceSizeUsesTraversalSnapshot() async throws {
        let home = try TemporaryHome.fixture(files: [
            "Library/Developer/CoreSimulator/Devices/AAA-111/data/tiny.bin": "tiny",
            "Library/Developer/CoreSimulator/Devices/BBB-222/data/huge.bin": "must-not-be-traversed",
        ])
        defer { home.remove() }

        let dataPath = home.path("Library/Developer/CoreSimulator/Devices/AAA-111/data")
        let sizedSiblingPath = home.path("Library/Developer/CoreSimulator/Devices/BBB-222/data")
        let snapshotSize: Int64 = 567_890_123
        let mock = MockShellExecutor()
        mock.setResponse(for: "xcrun simctl list devices -j", stdout: """
        {
          "devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-18-5": [
              {"name": "iPhone 16", "udid": "AAA-111", "dataPath": "\(dataPath)"},
              {"name": "iPhone 16 Pro", "udid": "BBB-222", "dataPath": "\(sizedSiblingPath)", "dataPathSize": 123456789}
            ]
          }
        }
        """)
        registerEmptyRuntimeResponses(mock)
        let module = IOSSimulatorsModule(homeDirectory: home.url, shell: mock)
        let fallback = ModuleDirectoryFallbackRecorder(sizes: [dataPath: snapshotSize])
        let store = TraversalSnapshotStore(
            roots: module.directorySizeRoots,
            builder: ModuleSnapshotBuilder(snapshots: [:]),
            fallback: fallback
        )

        let result = try await module.scan(context: ScanContext(traversalStore: store))

        #expect(module.directorySizeRoots.isEmpty)
        #expect(result.items.first { ($0.subcategory ?? "").hasPrefix("devices:") }?.size == snapshotSize + 123_456_789)
        #expect(await fallback.requestedPaths == [dataPath])
        #expect(!(await fallback.requestedPaths).contains(sizedSiblingPath))
    }

    @Test("Device path is real directory, not UDIDs")
    func pathIsNotUDIDs() async throws {
        let mock = MockShellExecutor()
        let json = """
        {
          "devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-18-5": [
              {"name": "iPhone 16", "udid": "AAA-111", "state": "Shutdown", "isAvailable": true, "dataPathSize": 100, "dataPath": "/Users/test/Library/Developer/CoreSimulator/Devices/AAA-111/data"}
            ]
          }
        }
        """
        mock.setResponse(for: "xcrun simctl list devices -j", stdout: json)
        registerEmptyRuntimeResponses(mock)

        let module = IOSSimulatorsModule(shell: mock)
        let result = try await module.scan(context: ScanContext())

        let deviceItem = result.items.first { ($0.subcategory ?? "").hasPrefix("devices:") }
        #expect(deviceItem?.path.contains("CoreSimulator") == true)
        #expect(deviceItem?.subcategory?.contains("AAA-111") == true)
    }

    @Test("Cleanup reports correct size per device")
    func cleanupReportsSize() async throws {
        let mock = MockShellExecutor()
        let json = """
        {
          "devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-17-0": [
              {"name": "iPhone 15", "udid": "CCC-333", "state": "Shutdown", "isAvailable": true, "dataPathSize": 200000000, "dataPath": "/tmp/CCC-333/data"}
            ]
          }
        }
        """
        mock.setResponse(for: "xcrun simctl list devices -j", stdout: json)
        registerEmptyRuntimeResponses(mock)
        mock.setResponse(for: "xcrun simctl delete CCC-333", stdout: "")

        let module = IOSSimulatorsModule(shell: mock)
        let scanResult = try await module.scan(context: ScanContext())
        let deviceItems = scanResult.items.filter { ($0.subcategory ?? "").hasPrefix("devices:") }
        let report = try await module.clean(items: deviceItems, dryRun: true)

        #expect(report.expectedSize == 200_000_000)
        #expect(report.actualFreed == 0)
        #expect(report.totalFreed == 0)
    }

    @Test("Semantic version: 18.10 > 18.9")
    func semanticVersionEdgeCase() async throws {
        let mock = MockShellExecutor()
        let json = """
        {
          "devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-18-10": [
              {"name": "iPhone 16", "udid": "D-1", "state": "Shutdown", "isAvailable": true, "dataPathSize": 100}
            ],
            "com.apple.CoreSimulator.SimRuntime.iOS-18-9": [
              {"name": "iPhone 16", "udid": "D-2", "state": "Shutdown", "isAvailable": true, "dataPathSize": 100}
            ]
          }
        }
        """
        mock.setResponse(for: "xcrun simctl list devices -j", stdout: json)
        registerEmptyRuntimeResponses(mock)

        let module = IOSSimulatorsModule(shell: mock)
        let result = try await module.scan(context: ScanContext())

        let deviceItems = result.items.filter { ($0.subcategory ?? "").hasPrefix("devices:") }
        let v1810 = deviceItems.first { $0.displayName.contains("18.10") }
        #expect(v1810 != nil)

        let v189 = deviceItems.first { $0.displayName.contains("18.9") }
        #expect(v189 != nil)
    }

    @Test("Clean deletes runtime via simctl runtime delete")
    func cleanDeletesRuntime() async throws {
        let mock = MockShellExecutor()
        // 空设备
        mock.setResponse(for: "xcrun simctl list devices -j", stdout: "{\"devices\":{}}")
        mock.setResponse(for: "xcrun simctl runtime list -j", stdout: "[]")
        mock.setResponse(for: "xcrun simctl list runtimes -j", stdout: "{\"runtimes\":[]}")

        // 模拟一个 runtime 项（手动构造 CleanableItem）
        let item = CleanableItem(
            path: "/Library/Developer/CoreSimulator/Volumes/iOS_21F79",
            displayName: "iOS 17.5 Runtime",
            size: 7_000_000_000,
            category: .iosSimulators,
            subcategory: "runtime:com.apple.CoreSimulator.SimRuntime.iOS-17-5",
            evidenceTags: ["simulator", "developer-tool", "runtime"]
        )

        mock.setResponse(for: "xcrun simctl runtime delete com.apple.CoreSimulator.SimRuntime.iOS-17-5", stdout: "")

        let module = IOSSimulatorsModule(shell: mock)
        let report = try await module.clean(items: [item], dryRun: false)

        #expect(report.successCount == 1)
        #expect(report.totalFreed == 7_000_000_000)
        // 确认调用了 simctl runtime delete
        let commands = mock.executedCommands.map { ([$0.command] + $0.arguments).joined(separator: " ") }
        #expect(commands.contains("xcrun simctl runtime delete com.apple.CoreSimulator.SimRuntime.iOS-17-5"))
    }

    @Test("Successful simctl command without deletion verification frees no bytes")
    func successfulCommandRequiresDeletionVerification() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("simulator-verification-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let item = CleanableItem(
            path: root.path,
            displayName: "Runtime",
            size: 4_096,
            category: .iosSimulators,
            subcategory: "runtime:verification-test"
        )
        let mock = MockShellExecutor()
        mock.setResponse(for: "xcrun simctl runtime delete verification-test")

        let report = try await IOSSimulatorsModule(shell: mock).clean(items: [item], dryRun: false)

        #expect(FileManager.default.fileExists(atPath: root.path))
        #expect(report.actualFreed == 0)
    }

    @Test("Non-file-backed runtime identifiers cannot verify deletion")
    func nonFileBackedRuntimeCannotVerifyDeletion() async throws {
        let item = CleanableItem(
            path: "com.apple.CoreSimulator.SimRuntime.iOS-verification",
            displayName: "Runtime",
            size: 8_192,
            category: .iosSimulators,
            subcategory: "runtime:non-file-backed"
        )
        let mock = MockShellExecutor()
        mock.setResponse(for: "xcrun simctl runtime delete non-file-backed")

        let report = try await IOSSimulatorsModule(shell: mock).clean(items: [item], dryRun: false)

        #expect(report.actualFreed == 0)
    }

    @Test("Module is available when xcrun exists")
    func checkAvailability() {
        let module = IOSSimulatorsModule()
        #expect(module.isAvailable() == true)
    }
}

@Suite("SemanticVersion Tests")
struct SemanticVersionTests {

    @Test("Parses major.minor")
    func parsesMajorMinor() {
        let v = SemanticVersion("18.5")
        #expect(v?.major == 18)
        #expect(v?.minor == 5)
        #expect(v?.patch == 0)
    }

    @Test("Parses major.minor.patch")
    func parsesMajorMinorPatch() {
        let v = SemanticVersion("17.5.1")
        #expect(v?.major == 17)
        #expect(v?.minor == 5)
        #expect(v?.patch == 1)
    }

    @Test("18.10 > 18.9")
    func twoDigitMinor() {
        let v1810 = SemanticVersion("18.10")!
        let v189 = SemanticVersion("18.9")!
        #expect(v1810 > v189)
    }

    @Test("Description omits patch when zero")
    func description() {
        #expect(SemanticVersion("18.5")?.description == "18.5")
        #expect(SemanticVersion("17.5.1")?.description == "17.5.1")
    }

    @Test("Returns nil for invalid input")
    func invalidInput() {
        #expect(SemanticVersion("abc") == nil)
        #expect(SemanticVersion("18") == nil)
    }
}
