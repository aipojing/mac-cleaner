import Testing
import Foundation
@testable import MacCleanerCore

@Suite("IOSSimulatorsModule Tests")
struct IOSSimulatorsModuleTests {

    private func deviceListJSON(_ udids: [String]) -> String {
        let devices = udids.map { "{\"udid\":\"\($0)\"}" }.joined(separator: ",")
        return "{\"devices\":{\"runtime\":[\(devices)]}}"
    }

    private func runtimeListJSON(_ identifiers: [String]) -> String {
        let runtimes = identifiers.map { "{\"identifier\":\"\($0)\"}" }.joined(separator: ",")
        return "{\"runtimes\":[\(runtimes)]}"
    }

    private func unequalDeviceScanJSON() -> String {
        """
        {
          "devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-18-0": [
              {"name":"A","udid":"AAA-111","dataPathSize":100,"dataPath":"/tmp/AAA-111/data"},
              {"name":"B","udid":"BBB-222","dataPathSize":200,"dataPath":"/tmp/BBB-222/data"}
            ]
          }
        }
        """
    }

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
        let runtimeID = "com.apple.CoreSimulator.SimRuntime.iOS-17-5"
        mock.setResponses(for: "xcrun simctl list runtimes -j", [
            ShellOutput(stdout: runtimeListJSON([runtimeID]), stderr: "", exitCode: 0),
            ShellOutput(stdout: runtimeListJSON([]), stderr: "", exitCode: 0),
        ])

        // 模拟一个 runtime 项（手动构造 CleanableItem）
        let item = CleanableItem(
            path: FileManager.default.temporaryDirectory
                .appendingPathComponent("runtime-positive-\(UUID().uuidString)")
                .path,
            displayName: "iOS 17.5 Runtime",
            size: 7_000_000_000,
            category: .iosSimulators,
            subcategory: "runtime:\(runtimeID)",
            evidenceTags: ["simulator", "developer-tool", "runtime"]
        )

        mock.setResponse(for: "xcrun simctl runtime delete \(runtimeID)", stdout: "")

        let module = IOSSimulatorsModule(shell: mock)
        let report = try await module.clean(items: [item], dryRun: false)

        #expect(report.successCount == 1)
        #expect(report.totalFreed == 7_000_000_000)
        // 确认调用了 simctl runtime delete
        let commands = mock.executedCommands.map { ([$0.command] + $0.arguments).joined(separator: " ") }
        #expect(commands.contains("xcrun simctl runtime delete \(runtimeID)"))
    }

    @Test("Grouped devices count only the first UDID when only it disappears")
    func groupedDevicesVerifyEachUDIDWhenOnlyFirstDisappears() async throws {
        let mock = MockShellExecutor()
        mock.setResponses(for: "xcrun simctl list devices -j", [
            ShellOutput(stdout: unequalDeviceScanJSON(), stderr: "", exitCode: 0),
            ShellOutput(stdout: deviceListJSON(["AAA-111", "BBB-222"]), stderr: "", exitCode: 0),
            ShellOutput(stdout: deviceListJSON(["BBB-222"]), stderr: "", exitCode: 0),
        ])
        registerEmptyRuntimeResponses(mock)
        mock.setResponse(for: "xcrun simctl delete AAA-111")
        mock.setResponse(for: "xcrun simctl delete BBB-222")
        let module = IOSSimulatorsModule(shell: mock)
        let scan = try await module.scan(context: ScanContext())
        let item = try #require(scan.items.first { ($0.subcategory ?? "").hasPrefix("devices:") })
        #expect(item.subcategory == "devices:v2:AAA-111=100,BBB-222=200")
        let listCallsBeforeClean = mock.executedCommands.filter {
            $0.arguments == ["simctl", "list", "devices", "-j"]
        }.count

        let report = try await module.clean(items: [item], dryRun: false)

        #expect(report.successCount == 1)
        #expect(report.failureCount == 1)
        #expect(report.expectedSize == 100)
        #expect(report.actualFreed == 100)
        #expect(report.deletedItems.first?.path == "device:AAA-111")
        let cleanupListCalls = mock.executedCommands.filter {
            $0.arguments == ["simctl", "list", "devices", "-j"]
        }.count - listCallsBeforeClean
        #expect(cleanupListCalls == 2)
    }

    @Test("Grouped devices count only the second UDID when only it disappears")
    func groupedDevicesVerifyEachUDIDWhenOnlySecondDisappears() async throws {
        let mock = MockShellExecutor()
        mock.setResponses(for: "xcrun simctl list devices -j", [
            ShellOutput(stdout: unequalDeviceScanJSON(), stderr: "", exitCode: 0),
            ShellOutput(stdout: deviceListJSON(["AAA-111", "BBB-222"]), stderr: "", exitCode: 0),
            ShellOutput(stdout: deviceListJSON(["AAA-111"]), stderr: "", exitCode: 0),
        ])
        registerEmptyRuntimeResponses(mock)
        mock.setResponse(for: "xcrun simctl delete AAA-111")
        mock.setResponse(for: "xcrun simctl delete BBB-222")
        let module = IOSSimulatorsModule(shell: mock)
        let scan = try await module.scan(context: ScanContext())
        let item = try #require(scan.items.first { ($0.subcategory ?? "").hasPrefix("devices:") })
        #expect(item.subcategory == "devices:v2:AAA-111=100,BBB-222=200")
        let listCallsBeforeClean = mock.executedCommands.filter {
            $0.arguments == ["simctl", "list", "devices", "-j"]
        }.count

        let report = try await module.clean(items: [item], dryRun: false)

        #expect(report.successCount == 1)
        #expect(report.failureCount == 1)
        #expect(report.expectedSize == 200)
        #expect(report.actualFreed == 200)
        #expect(report.deletedItems.first?.path == "device:BBB-222")
        let cleanupListCalls = mock.executedCommands.filter {
            $0.arguments == ["simctl", "list", "devices", "-j"]
        }.count - listCallsBeforeClean
        #expect(cleanupListCalls == 2)
    }

    @Test("Multiple runtimes use one pre-list and one post-list")
    func runtimeCleanupUsesBatchVerification() async throws {
        let mock = MockShellExecutor()
        let runtimeIDs = ["runtime-one", "runtime-two"]
        mock.setResponses(for: "xcrun simctl list runtimes -j", [
            ShellOutput(stdout: runtimeListJSON(runtimeIDs), stderr: "", exitCode: 0),
            ShellOutput(stdout: runtimeListJSON([]), stderr: "", exitCode: 0),
        ])
        for identifier in runtimeIDs {
            mock.setResponse(for: "xcrun simctl runtime delete \(identifier)")
        }
        let items = [
            CleanableItem(
                path: "runtime-one",
                displayName: "One",
                size: 1_000,
                category: .iosSimulators,
                subcategory: "runtime:runtime-one"
            ),
            CleanableItem(
                path: "runtime-two",
                displayName: "Two",
                size: 2_000,
                category: .iosSimulators,
                subcategory: "runtime:runtime-two"
            ),
        ]

        let report = try await IOSSimulatorsModule(shell: mock).clean(items: items, dryRun: false)

        #expect(report.successCount == 2)
        #expect(report.expectedSize == 3_000)
        #expect(report.actualFreed == 3_000)
        let listCalls = mock.executedCommands.filter {
            $0.arguments == ["simctl", "list", "runtimes", "-j"]
        }
        #expect(listCalls.count == 2)
    }

    @Test("Malformed v2 device payloads fail without guessing bytes")
    func malformedV2DevicePayloadsFailConservatively() async throws {
        let malformed: [(payload: String, total: Int64)] = [
            ("devices:v2:", 0),
            ("devices:v2:AAA=1,AAA=2", 3),
            ("devices:v2:AAA=-1", -1),
            ("devices:v2:AAA=9223372036854775808", .max),
            ("devices:v2:AAA=9223372036854775807,BBB=1", .max),
            ("devices:v2:AAA=100,BBB=200", 999),
            ("devices:v2:AAA=+1", 1),
            ("devices:v2:AAA=01", 1),
        ]

        for entry in malformed {
            let item = CleanableItem(
                path: "simctl://devices",
                displayName: "Malformed",
                size: entry.total,
                category: .iosSimulators,
                subcategory: entry.payload
            )
            let report = try await IOSSimulatorsModule(shell: MockShellExecutor())
                .clean(items: [item], dryRun: true)

            #expect(report.successCount == 0, "payload: \(entry.payload)")
            #expect(report.failureCount == 1, "payload: \(entry.payload)")
            #expect(report.expectedSize == 0, "payload: \(entry.payload)")
            #expect(report.actualFreed == 0, "payload: \(entry.payload)")
        }
    }

    @Test("Legacy grouped devices only count bytes when the whole group verifies")
    func legacyGroupedDevicesAreConservativeForPartialOutcomes() async throws {
        let partial = MockShellExecutor()
        partial.setResponses(for: "xcrun simctl list devices -j", [
            ShellOutput(stdout: deviceListJSON(["AAA", "BBB"]), stderr: "", exitCode: 0),
            ShellOutput(stdout: deviceListJSON(["BBB"]), stderr: "", exitCode: 0),
        ])
        partial.setResponse(for: "xcrun simctl delete AAA")
        partial.setResponse(for: "xcrun simctl delete BBB")
        let item = CleanableItem(
            path: "simctl://devices",
            displayName: "Legacy",
            size: 300,
            category: .iosSimulators,
            subcategory: "devices:AAA,BBB"
        )

        let partialReport = try await IOSSimulatorsModule(shell: partial)
            .clean(items: [item], dryRun: false)

        #expect(partialReport.successCount == 0)
        #expect(partialReport.failureCount > 0)
        #expect(partialReport.expectedSize == 0)
        #expect(partialReport.actualFreed == 0)

        let complete = MockShellExecutor()
        complete.setResponses(for: "xcrun simctl list devices -j", [
            ShellOutput(stdout: deviceListJSON(["AAA", "BBB"]), stderr: "", exitCode: 0),
            ShellOutput(stdout: deviceListJSON([]), stderr: "", exitCode: 0),
        ])
        complete.setResponse(for: "xcrun simctl delete AAA")
        complete.setResponse(for: "xcrun simctl delete BBB")

        let completeReport = try await IOSSimulatorsModule(shell: complete)
            .clean(items: [item], dryRun: false)

        #expect(completeReport.successCount == 1)
        #expect(completeReport.failureCount == 0)
        #expect(completeReport.expectedSize == 300)
        #expect(completeReport.actualFreed == 300)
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

    @Test("Already-missing absolute runtime path cannot prove freed bytes")
    func alreadyMissingAbsoluteRuntimePathCannotVerifyDeletion() async throws {
        let runtimeID = "pre-missing-runtime"
        let item = CleanableItem(
            path: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .path,
            displayName: "Runtime",
            size: 16_384,
            category: .iosSimulators,
            subcategory: "runtime:\(runtimeID)"
        )
        let mock = MockShellExecutor()
        mock.setResponse(
            for: "xcrun simctl list runtimes -j",
            stdout: runtimeListJSON([])
        )
        mock.setResponse(for: "xcrun simctl runtime delete \(runtimeID)")

        let report = try await IOSSimulatorsModule(shell: mock).clean(items: [item], dryRun: false)

        #expect(report.successCount == 0)
        #expect(report.failureCount == 1)
        #expect(report.expectedSize == 0)
        #expect(report.actualFreed == 0)
        #expect(!mock.executedCommands.contains { $0.arguments.contains("delete") })
    }

    @Test("Unparseable post-delete runtime state cannot prove freed bytes")
    func unparseableRuntimeVerificationCannotProveDeletion() async throws {
        let runtimeID = "unparseable-runtime"
        let item = CleanableItem(
            path: "/tmp/nonexistent-runtime-\(UUID().uuidString)",
            displayName: "Runtime",
            size: 32_768,
            category: .iosSimulators,
            subcategory: "runtime:\(runtimeID)"
        )
        let mock = MockShellExecutor()
        mock.setResponses(for: "xcrun simctl list runtimes -j", [
            ShellOutput(stdout: runtimeListJSON([runtimeID]), stderr: "", exitCode: 0),
            ShellOutput(stdout: "not-json", stderr: "", exitCode: 0),
        ])
        mock.setResponse(for: "xcrun simctl runtime delete \(runtimeID)")

        let report = try await IOSSimulatorsModule(shell: mock).clean(items: [item], dryRun: false)

        #expect(report.successCount == 0)
        #expect(report.failureCount == 1)
        #expect(report.expectedSize == 0)
        #expect(report.actualFreed == 0)
    }

    @Test("Malformed device identity entries invalidate pre and post snapshots")
    func malformedDeviceIdentityEntriesInvalidateSnapshots() async throws {
        let malformedStates = [
            "{\"devices\":{\"runtime\":[{\"name\":\"missing\"}]}}",
            "{\"devices\":{\"runtime\":[{\"udid\":\"\"}]}}",
            "{\"devices\":{\"runtime\":[{\"udid\":42}]}}",
        ]
        let item = CleanableItem(
            path: "simctl://devices",
            displayName: "Device",
            size: 100,
            category: .iosSimulators,
            subcategory: "devices:AAA"
        )

        for malformed in malformedStates {
            for malformedIsPostState in [false, true] {
                let mock = MockShellExecutor()
                let states = malformedIsPostState
                    ? [deviceListJSON(["AAA"]), malformed]
                    : [malformed]
                mock.setResponses(
                    for: "xcrun simctl list devices -j",
                    states.map { ShellOutput(stdout: $0, stderr: "", exitCode: 0) }
                )
                mock.setResponse(for: "xcrun simctl delete AAA")

                let report = try await IOSSimulatorsModule(shell: mock)
                    .clean(items: [item], dryRun: false)

                #expect(report.successCount == 0)
                #expect(report.expectedSize == 0)
                #expect(report.actualFreed == 0)
            }
        }
    }

    @Test("Malformed runtime identity entries invalidate pre and post snapshots")
    func malformedRuntimeIdentityEntriesInvalidateSnapshots() async throws {
        let malformedStates = [
            "{\"runtimes\":[{\"name\":\"missing\"}]}",
            "{\"runtimes\":[{\"identifier\":\"\"}]}",
            "{\"runtimes\":[{\"identifier\":42}]}",
        ]
        let item = CleanableItem(
            path: "runtime",
            displayName: "Runtime",
            size: 100,
            category: .iosSimulators,
            subcategory: "runtime:runtime"
        )

        for malformed in malformedStates {
            for malformedIsPostState in [false, true] {
                let mock = MockShellExecutor()
                let states = malformedIsPostState
                    ? [runtimeListJSON(["runtime"]), malformed]
                    : [malformed]
                mock.setResponses(
                    for: "xcrun simctl list runtimes -j",
                    states.map { ShellOutput(stdout: $0, stderr: "", exitCode: 0) }
                )
                mock.setResponse(for: "xcrun simctl runtime delete runtime")

                let report = try await IOSSimulatorsModule(shell: mock)
                    .clean(items: [item], dryRun: false)

                #expect(report.successCount == 0)
                #expect(report.expectedSize == 0)
                #expect(report.actualFreed == 0)
            }
        }
    }

    @Test("Invalid pre snapshots preserve failure-detail sizes and granularity")
    func invalidPreSnapshotsPreserveFailureDetails() async throws {
        let mock = MockShellExecutor()
        mock.setResponse(for: "xcrun simctl list devices -j", stdout: "not-json")
        mock.setResponse(for: "xcrun simctl list runtimes -j", stdout: "not-json")
        let items = snapshotFailureItems()

        let report = try await IOSSimulatorsModule(shell: mock).clean(items: items, dryRun: false)

        #expect(report.successCount == 0)
        #expect(report.failureCount == 5)
        #expect(report.expectedSize == 0)
        #expect(report.actualFreed == 0)
        assertSnapshotFailureDetails(report.failedItems)
        #expect(!mock.executedCommands.contains { $0.arguments.contains("delete") })
    }

    @Test("Invalid post snapshots preserve failure-detail sizes and granularity")
    func invalidPostSnapshotsPreserveFailureDetails() async throws {
        let mock = MockShellExecutor()
        mock.setResponses(for: "xcrun simctl list devices -j", [
            ShellOutput(stdout: deviceListJSON(["AAA", "BBB", "LEGACY-A", "LEGACY-B"]), stderr: "", exitCode: 0),
            ShellOutput(stdout: "not-json", stderr: "", exitCode: 0),
        ])
        mock.setResponses(for: "xcrun simctl list runtimes -j", [
            ShellOutput(stdout: runtimeListJSON(["runtime-a", "runtime-b"]), stderr: "", exitCode: 0),
            ShellOutput(stdout: "not-json", stderr: "", exitCode: 0),
        ])
        for udid in ["AAA", "BBB", "LEGACY-A", "LEGACY-B"] {
            mock.setResponse(for: "xcrun simctl delete \(udid)")
        }
        for identifier in ["runtime-a", "runtime-b"] {
            mock.setResponse(for: "xcrun simctl runtime delete \(identifier)")
        }

        let report = try await IOSSimulatorsModule(shell: mock)
            .clean(items: snapshotFailureItems(), dryRun: false)

        #expect(report.successCount == 0)
        #expect(report.failureCount == 5)
        #expect(report.expectedSize == 0)
        #expect(report.actualFreed == 0)
        assertSnapshotFailureDetails(report.failedItems)
    }

    @Test("Boolean device dataPathSize is not published as a byte fact")
    func booleanDeviceSizeIsRejected() async throws {
        for value in ["true", "false"] {
            let mock = MockShellExecutor()
            mock.setResponse(for: "xcrun simctl list devices -j", stdout: """
            {"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-18-0":[
              {"udid":"BOOL-DEVICE","dataPathSize":\(value)}
            ]}}
            """)
            registerEmptyRuntimeResponses(mock)

            let result = try await IOSSimulatorsModule(shell: mock).scan(context: ScanContext())

            #expect(result.items.isEmpty, "Boolean value: \(value)")
        }
    }

    @Test("Boolean runtime sizeBytes is not published as a byte fact")
    func booleanRuntimeSizeIsRejected() async throws {
        for value in ["true", "false"] {
            let mock = MockShellExecutor()
            mock.setResponse(for: "xcrun simctl list devices -j", stdout: "{\"devices\":{}}")
            mock.setResponse(for: "xcrun simctl runtime list -j", stdout: """
            [{"identifier":"BOOL-RUNTIME","version":"18.0","sizeBytes":\(value)}]
            """)
            mock.setResponse(for: "xcrun simctl list runtimes -j", stdout: "{\"runtimes\":[]}")

            let result = try await IOSSimulatorsModule(shell: mock).scan(context: ScanContext())

            #expect(result.items.isEmpty, "Boolean value: \(value)")
        }
    }

    @Test("Duplicate runtime selections are all rejected independent of input order")
    func duplicateRuntimesAreRejectedDeterministically() async throws {
        for sizes in [[Int64(100), 200], [Int64(200), 100]] {
            let mock = MockShellExecutor()
            mock.setResponses(for: "xcrun simctl list runtimes -j", [
                ShellOutput(stdout: runtimeListJSON(["duplicate"]), stderr: "", exitCode: 0),
                ShellOutput(stdout: runtimeListJSON([]), stderr: "", exitCode: 0),
            ])
            mock.setResponse(for: "xcrun simctl runtime delete duplicate")
            let items = sizes.map { size in
                CleanableItem(
                    path: "runtime-\(size)",
                    displayName: "Duplicate",
                    size: size,
                    category: .iosSimulators,
                    subcategory: "runtime:duplicate"
                )
            }

            let report = try await IOSSimulatorsModule(shell: mock).clean(items: items, dryRun: false)

            #expect(report.successCount == 0)
            #expect(report.failureCount == 2)
            #expect(report.expectedSize == 0)
            #expect(report.actualFreed == 0)
            #expect(report.failedItems.map(\.expectedSize) == [100, 200])
            #expect(mock.executedCommands.isEmpty)
        }
    }

    private func snapshotFailureItems() -> [CleanableItem] {
        [
            CleanableItem(
                path: "v2-group",
                displayName: "V2",
                size: 300,
                category: .iosSimulators,
                subcategory: "devices:v2:AAA=100,BBB=200"
            ),
            CleanableItem(
                path: "legacy-group",
                displayName: "Legacy",
                size: 300,
                category: .iosSimulators,
                subcategory: "devices:LEGACY-A,LEGACY-B"
            ),
            CleanableItem(
                path: "runtime-a",
                displayName: "Runtime A",
                size: 400,
                category: .iosSimulators,
                subcategory: "runtime:runtime-a"
            ),
            CleanableItem(
                path: "runtime-b",
                displayName: "Runtime B",
                size: 500,
                category: .iosSimulators,
                subcategory: "runtime:runtime-b"
            ),
        ]
    }

    private func assertSnapshotFailureDetails(_ failures: [FailedItem]) {
        let details = Dictionary(uniqueKeysWithValues: failures.map { ($0.path, $0.expectedSize) })
        #expect(details == [
            "device:AAA": 100,
            "device:BBB": 200,
            "legacy-group": 300,
            "runtime:runtime-a": 400,
            "runtime:runtime-b": 500,
        ])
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
