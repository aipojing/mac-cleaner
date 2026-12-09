import Foundation
import CoreFoundation

public struct IOSSimulatorsModule: CleanerModule {
    public let identifier = ModuleIdentifier.iosSimulators
    public let displayName = "iOS 模拟器"
    public let description = "模拟器设备实例和运行时镜像"

    private let shell: ShellExecutor
    private let home: String
    private let identityProvider: any FileIdentityProviding
    private let scanCommandTimeout: Duration

    /// 只读 `simctl list` 的默认时限。删除命令不使用它。
    public static let defaultScanCommandTimeout: Duration = .seconds(15)

    public init(
        homeDirectory: URL? = nil,
        shell: ShellExecutor = ProcessRunner(),
        identityProvider: any FileIdentityProviding = POSIXFileIdentityProvider(),
        scanCommandTimeout: Duration = IOSSimulatorsModule.defaultScanCommandTimeout
    ) {
        self.home = homeDirectory?.path ?? DiskScanner.homeDirectory
        self.shell = shell
        self.identityProvider = identityProvider
        self.scanCommandTimeout = scanCommandTimeout
    }

    private struct SimulatorScanSlice: Sendable {
        var items: [CleanableItem] = []
        var issues: [ScanIssue] = []
    }

    /// 扫描列表走短时限。删除与删除后的核对列表仍用原始执行器。
    private func runScanCommand(_ arguments: [String]) async throws -> ShellOutput {
        try await TimeoutShellExecutor(base: shell, timeout: scanCommandTimeout)
            .run("xcrun", arguments: arguments)
    }

    private func timeoutIssue(_ error: ShellCommandTimeoutError) -> ScanIssue {
        ScanIssue(path: error.command, reason: .timedOut, message: "\(error)，已跳过该列表")
    }

    public var directorySizeRoots: [String] {
        // simctl 数据决定哪些精确 data/runtime 路径缺少尺寸；
        // 这些动态路径交给 TraversalSnapshotStore 的按路径 fallback，
        // 不预先遍历 Devices/Volumes/Runtimes 整棵父树。
        []
    }

    public func isAvailable() -> Bool {
        FileManager.default.fileExists(atPath: "/usr/bin/xcrun")
    }

    public func scan(context: ScanContext) async throws -> ScanResult {
        let start = Date()
        // 设备列表与 runtime 列表互不依赖，并行执行。
        async let deviceSlice = scanDevices(context: context)
        async let runtimeSlice = scanRuntimes(context: context)
        let devices = try await deviceSlice
        let runtimes = try await runtimeSlice
        let items = devices.items + runtimes.items

        return ScanResult(
            module: .iosSimulators,
            items: await context.recordIdentities(of: items),
            scanDuration: Date().timeIntervalSince(start),
            issues: devices.issues + runtimes.issues
        )
    }

    // MARK: - 扫描设备实例

    private func scanDevices(context: ScanContext) async throws -> SimulatorScanSlice {
        let output: ShellOutput
        do {
            output = try await runScanCommand(["simctl", "list", "devices", "-j"])
        } catch let error as CancellationError {
            throw error
        } catch let error as ShellCommandTimeoutError {
            return SimulatorScanSlice(issues: [timeoutIssue(error)])
        }
        guard output.isSuccess,
              let data = output.stdout.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let devices = json["devices"] as? [String: [[String: Any]]]
        else { return SimulatorScanSlice() }

        var runtimeGroups: [(runtime: String, version: SemanticVersion, devices: [[String: Any]])] = []

        for (runtimeKey, deviceList) in devices {
            guard !deviceList.isEmpty else { continue }
            let versionStr = parseVersionString(from: runtimeKey)
            guard let version = SemanticVersion(versionStr) else { continue }
            runtimeGroups.append((runtimeKey, version, deviceList))
        }

        runtimeGroups.sort { $0.version > $1.version }

        var items: [CleanableItem] = []
        for group in runtimeGroups {
            var totalSize: Int64 = 0
            var sizedDevices: [(udid: String, expectedSize: Int64)] = []
            var seenUDIDs: Set<String> = []
            var dataPaths: [String] = []
            var validGroup = true

            for device in group.devices {
                guard let udid = device["udid"] as? String,
                      Self.isValidPayloadIdentifier(udid),
                      seenUDIDs.insert(udid).inserted
                else {
                    validGroup = false
                    break
                }

                if let dp = device["dataPath"] as? String {
                    dataPaths.append(dp)
                }

                let expectedSize: Int64
                if let rawSize = device["dataPathSize"] {
                    guard let size = Self.int64Value(rawSize), size >= 0 else {
                        validGroup = false
                        break
                    }
                    expectedSize = size
                } else if let dp = device["dataPath"] as? String {
                    let size = try await context.directoryMeasurement(at: dp).allocatedBytes
                    guard size >= 0 else {
                        validGroup = false
                        break
                    }
                    expectedSize = size
                } else {
                    expectedSize = 0
                }

                let (nextTotal, overflow) = totalSize.addingReportingOverflow(expectedSize)
                guard !overflow else {
                    validGroup = false
                    break
                }
                totalSize = nextTotal
                sizedDevices.append((udid, expectedSize))
            }

            guard validGroup, !sizedDevices.isEmpty else { continue }
            sizedDevices.sort { $0.udid < $1.udid }

            // path 使用 CoreSimulator/Devices 根目录，说明删除操作的真实范围
            // 实际删除通过 v2 subcategory 中严格绑定的 UDID/size 执行。
            let devicesRoot = dataPaths.first
                .map { ($0 as NSString).deletingLastPathComponent } ?? "simctl://devices"
            let payload = sizedDevices
                .map { "\($0.udid)=\($0.expectedSize)" }
                .joined(separator: ",")

            items.append(CleanableItem(
                path: devicesRoot,
                displayName: "iOS \(group.version) 设备 (\(group.devices.count) 台)",
                size: totalSize,
                category: .iosSimulators,
                // v2 格式: devices:v2:<udid>=<size>,...
                subcategory: "devices:v2:" + payload,
                evidenceTags: ["simulator", "developer-tool", "device-data"]
            ))
        }
        return SimulatorScanSlice(items: items)
    }

    // MARK: - 扫描 Runtime 镜像

    private func scanRuntimes(context: ScanContext) async throws -> SimulatorScanSlice {
        // Xcode 15+ 支持 simctl runtime list
        let output: ShellOutput
        do {
            output = try await runScanCommand(["simctl", "runtime", "list", "-j"])
        } catch let error as CancellationError {
            throw error
        } catch let error as ShellCommandTimeoutError {
            return SimulatorScanSlice(issues: [timeoutIssue(error)])
        }
        guard output.isSuccess,
              let data = output.stdout.data(using: .utf8),
              let runtimes = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return SimulatorScanSlice() }

        // 也从 simctl list runtimes 获取可用状态
        var issues: [ScanIssue] = []
        let listOutput: ShellOutput
        do {
            listOutput = try await runScanCommand(["simctl", "list", "runtimes", "-j"])
        } catch let error as CancellationError {
            throw error
        } catch let error as ShellCommandTimeoutError {
            issues.append(timeoutIssue(error))
            listOutput = ShellOutput(stdout: "", stderr: "", exitCode: 1)
        }
        let availableIdentifiers: Set<String> = {
            guard let data = listOutput.stdout.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rtList = json["runtimes"] as? [[String: Any]]
            else { return [] }
            return Set(rtList.filter { $0["isAvailable"] as? Bool == true }
                .compactMap { $0["identifier"] as? String })
        }()

        var items: [CleanableItem] = []

        for rt in runtimes {
            guard let identifier = rt["identifier"] as? String,
                  let versionStr = rt["version"] as? String
            else { continue }

            let sizeBytes: Int64
            if let rawSize = rt["sizeBytes"] {
                guard let size = Self.int64Value(rawSize) else { continue }
                sizeBytes = size
            } else {
                // 从 runtimeBundlePath 或 cryptexDiskImage 计算
                if let bundlePath = rt["runtimeBundlePath"] as? String {
                    sizeBytes = try await context.directoryMeasurement(at: bundlePath).allocatedBytes
                } else {
                    continue
                }
            }

            guard sizeBytes > 0 else { continue }
            let platform = rt["platform"] as? String ?? "iOS"
            let runtimePath = rt["runtimeBundlePath"] as? String
                ?? rt["cryptexDiskImage"] as? String ?? identifier

            items.append(CleanableItem(
                path: runtimePath,
                displayName: "\(platform) \(versionStr) Runtime",
                size: sizeBytes,
                category: .iosSimulators,
                // 前缀 "runtime:" 标识这是 runtime 项
                subcategory: "runtime:" + identifier,
                evidenceTags: ["simulator", "developer-tool", "runtime"]
            ))
        }
        return SimulatorScanSlice(items: items, issues: issues)
    }

    // MARK: - 清理

    public func clean(items: [CleanableItem], dryRun: Bool) async throws -> CleanupReport {
        // 先删设备，再删 runtime（runtime 依赖设备先清除）
        let deviceItems = items.filter { ($0.subcategory ?? "").hasPrefix("devices:") }
        let runtimeItems = items.filter { ($0.subcategory ?? "").hasPrefix("runtime:") }
        let deviceResult = await cleanDevices(items: deviceItems, dryRun: dryRun)
        let runtimeResult = await cleanRuntimes(items: runtimeItems, dryRun: dryRun)

        return CleanupReport(
            module: .iosSimulators,
            deletedItems: deviceResult.deleted + runtimeResult.deleted,
            failedItems: deviceResult.failed + runtimeResult.failed,
            dryRun: dryRun
        )
    }

    private struct CleanupBatchResult {
        var deleted: [CleanedItem] = []
        var failed: [FailedItem] = []
    }

    private struct DeviceTarget {
        let udid: String
        let expectedSize: Int64?
    }

    private struct DeviceGroup {
        let path: String
        let totalExpectedSize: Int64
        let targets: [DeviceTarget]

        var hasExactSizes: Bool { targets.allSatisfy { $0.expectedSize != nil } }
    }

    private struct RuntimeTarget {
        let identifier: String
        let expectedSize: Int64
        let sourcePath: String
    }

    private struct DeleteAttempt {
        let succeeded: Bool
        let error: String
        let reason: FailureReason
    }

    private func cleanDevices(items: [CleanableItem], dryRun: Bool) async -> CleanupBatchResult {
        var result = CleanupBatchResult()
        var parsedGroups: [DeviceGroup] = []

        for item in items {
            guard let group = Self.parseDeviceGroup(item) else {
                result.failed.append(Self.invalidPayloadFailure(path: item.path))
                continue
            }
            parsedGroups.append(group)
        }

        let occurrences = Dictionary(
            grouping: parsedGroups.flatMap(\.targets).map(\.udid),
            by: { $0 }
        ).mapValues(\.count)
        let validGroups = parsedGroups.filter { group in
            let hasDuplicate = group.targets.contains { occurrences[$0.udid, default: 0] > 1 }
            if hasDuplicate {
                result.failed.append(Self.invalidPayloadFailure(path: group.path))
            }
            return !hasDuplicate
        }

        if dryRun {
            for group in validGroups {
                if group.hasExactSizes {
                    for target in group.targets {
                        result.deleted.append(.previewed(
                            path: "device:\(target.udid)",
                            expectedSize: target.expectedSize ?? 0
                        ))
                    }
                } else {
                    result.deleted.append(.previewed(
                        path: group.path,
                        expectedSize: group.totalExpectedSize
                    ))
                }
            }
            return result
        }

        let targets = validGroups.flatMap(\.targets)
        guard !targets.isEmpty else { return result }
        guard let before = await listedDeviceUDIDs() else {
            for group in validGroups {
                result.failed.append(contentsOf: Self.deviceVerificationFailures(
                    group: group,
                    message: "无法解析删除前的模拟器设备状态"
                ))
            }
            return result
        }

        var attempts: [String: DeleteAttempt] = [:]
        for target in targets {
            guard before.contains(target.udid) else {
                attempts[target.udid] = DeleteAttempt(
                    succeeded: false,
                    error: "删除前状态中不存在该模拟器设备",
                    reason: .notFound
                )
                continue
            }
            attempts[target.udid] = await deleteDevice(target.udid)
        }

        guard let after = await listedDeviceUDIDs() else {
            for group in validGroups {
                result.failed.append(contentsOf: Self.deviceVerificationFailures(
                    group: group,
                    message: "无法解析删除后的模拟器设备状态"
                ))
            }
            return result
        }

        for group in validGroups {
            let verifiedUDIDs = Set(group.targets.compactMap { target in
                attempts[target.udid]?.succeeded == true && !after.contains(target.udid)
                    ? target.udid : nil
            })

            if group.hasExactSizes {
                for target in group.targets {
                    if verifiedUDIDs.contains(target.udid) {
                        result.deleted.append(.permanentlyRemoved(
                            path: "device:\(target.udid)",
                            expectedSize: target.expectedSize ?? 0,
                            verified: true
                        ))
                    } else {
                        let attempt = attempts[target.udid]
                        result.failed.append(FailedItem(
                            path: "device:\(target.udid)",
                            error: attempt?.error.isEmpty == false
                                ? attempt!.error
                                : "无法确认模拟器设备已删除",
                            reason: attempt?.reason ?? .unknown,
                            expectedSize: target.expectedSize ?? 0
                        ))
                    }
                }
            } else if verifiedUDIDs.count == group.targets.count {
                result.deleted.append(.permanentlyRemoved(
                    path: group.path,
                    expectedSize: group.totalExpectedSize,
                    verified: true
                ))
            } else {
                let failedAttempt = group.targets.compactMap { attempts[$0.udid] }
                    .first { !$0.succeeded }
                result.failed.append(FailedItem(
                    path: group.path,
                    error: failedAttempt?.error.isEmpty == false
                        ? failedAttempt!.error
                        : "legacy 设备组未完整验证删除，无法保守归属字节",
                    reason: failedAttempt?.reason ?? .unknown,
                    expectedSize: group.totalExpectedSize
                ))
            }
        }
        return result
    }

    private func cleanRuntimes(items: [CleanableItem], dryRun: Bool) async -> CleanupBatchResult {
        var result = CleanupBatchResult()
        var parsedTargets: [RuntimeTarget] = []

        for item in items {
            let prefix = "runtime:"
            guard item.size >= 0,
                  let subcategory = item.subcategory,
                  subcategory.hasPrefix(prefix)
            else {
                result.failed.append(Self.invalidPayloadFailure(path: item.path))
                continue
            }
            let identifier = String(subcategory.dropFirst(prefix.count))
            guard Self.isValidPayloadIdentifier(identifier) else {
                result.failed.append(Self.invalidPayloadFailure(path: item.path))
                continue
            }
            parsedTargets.append(RuntimeTarget(
                identifier: identifier,
                expectedSize: item.size,
                sourcePath: item.path
            ))
        }

        let occurrences = Dictionary(grouping: parsedTargets, by: \.identifier)
        let duplicateTargets = parsedTargets
            .filter { occurrences[$0.identifier, default: []].count > 1 }
            .sorted {
                if $0.identifier != $1.identifier { return $0.identifier < $1.identifier }
                if $0.expectedSize != $1.expectedSize { return $0.expectedSize < $1.expectedSize }
                return $0.sourcePath < $1.sourcePath
            }
        result.failed.append(contentsOf: duplicateTargets.map {
            Self.invalidPayloadFailure(path: $0.sourcePath, expectedSize: $0.expectedSize)
        })
        let targets = parsedTargets.filter {
            occurrences[$0.identifier, default: []].count == 1
        }

        if dryRun {
            result.deleted = targets.map {
                .previewed(path: "runtime:\($0.identifier)", expectedSize: $0.expectedSize)
            }
            return result
        }
        guard !targets.isEmpty else { return result }
        guard let before = await listedRuntimeIdentifiers() else {
            result.failed.append(contentsOf: targets.map {
                Self.verificationFailure(
                    path: "runtime:\($0.identifier)",
                    message: "无法解析删除前的模拟器运行时状态",
                    expectedSize: $0.expectedSize
                )
            })
            return result
        }

        var attempts: [String: DeleteAttempt] = [:]
        for target in targets {
            guard before.contains(target.identifier) else {
                attempts[target.identifier] = DeleteAttempt(
                    succeeded: false,
                    error: "删除前状态中不存在该模拟器运行时",
                    reason: .notFound
                )
                continue
            }
            attempts[target.identifier] = await deleteRuntime(target.identifier)
        }

        guard let after = await listedRuntimeIdentifiers() else {
            result.failed.append(contentsOf: targets.map {
                Self.verificationFailure(
                    path: "runtime:\($0.identifier)",
                    message: "无法解析删除后的模拟器运行时状态",
                    expectedSize: $0.expectedSize
                )
            })
            return result
        }

        for target in targets {
            let attempt = attempts[target.identifier]
            if attempt?.succeeded == true && !after.contains(target.identifier) {
                result.deleted.append(.permanentlyRemoved(
                    path: "runtime:\(target.identifier)",
                    expectedSize: target.expectedSize,
                    verified: true
                ))
            } else {
                result.failed.append(FailedItem(
                    path: "runtime:\(target.identifier)",
                    error: attempt?.error.isEmpty == false
                        ? attempt!.error
                        : "无法确认模拟器运行时已删除",
                    reason: attempt?.reason ?? .unknown,
                    expectedSize: target.expectedSize
                ))
            }
        }
        return result
    }

    private func deleteDevice(_ udid: String) async -> DeleteAttempt {
        await runDelete(arguments: ["simctl", "delete", udid])
    }

    private func deleteRuntime(_ identifier: String) async -> DeleteAttempt {
        await runDelete(arguments: ["simctl", "runtime", "delete", identifier])
    }

    private func runDelete(arguments: [String]) async -> DeleteAttempt {
        do {
            let output = try await shell.run("xcrun", arguments: arguments)
            guard output.isSuccess else {
                let reason: FailureReason = output.stderr.localizedCaseInsensitiveContains("permission")
                    ? .permissionDenied : .unknown
                return DeleteAttempt(succeeded: false, error: output.stderr, reason: reason)
            }
            return DeleteAttempt(succeeded: true, error: "", reason: .unknown)
        } catch {
            return DeleteAttempt(
                succeeded: false,
                error: error.localizedDescription,
                reason: .unknown
            )
        }
    }

    private func listedDeviceUDIDs() async -> Set<String>? {
        guard let output = try? await shell.run(
            "xcrun",
            arguments: ["simctl", "list", "devices", "-j"]
        ), output.isSuccess,
        let data = output.stdout.data(using: .utf8),
        let response = try? JSONDecoder().decode(DeviceListResponse.self, from: data)
        else { return nil }

        let identifiers = response.devices.values.flatMap { $0 }.map(\.udid)
        guard identifiers.allSatisfy(Self.isValidPayloadIdentifier),
              Set(identifiers).count == identifiers.count
        else { return nil }
        return Set(identifiers)
    }

    private func listedRuntimeIdentifiers() async -> Set<String>? {
        guard let output = try? await shell.run(
            "xcrun",
            arguments: ["simctl", "list", "runtimes", "-j"]
        ), output.isSuccess,
        let data = output.stdout.data(using: .utf8),
        let response = try? JSONDecoder().decode(RuntimeListResponse.self, from: data)
        else { return nil }

        let identifiers = response.runtimes.map(\.identifier)
        guard identifiers.allSatisfy(Self.isValidPayloadIdentifier),
              Set(identifiers).count == identifiers.count
        else { return nil }
        return Set(identifiers)
    }

    private struct DeviceListResponse: Decodable {
        let devices: [String: [DeviceIdentity]]
    }

    private struct DeviceIdentity: Decodable {
        let udid: String
    }

    private struct RuntimeListResponse: Decodable {
        let runtimes: [RuntimeIdentity]
    }

    private struct RuntimeIdentity: Decodable {
        let identifier: String
    }

    private static func parseDeviceGroup(_ item: CleanableItem) -> DeviceGroup? {
        guard item.size >= 0, let subcategory = item.subcategory else { return nil }
        let v2Prefix = "devices:v2:"
        if subcategory.hasPrefix(v2Prefix) {
            let payload = String(subcategory.dropFirst(v2Prefix.count))
            let entries = payload.split(separator: ",", omittingEmptySubsequences: false)
            guard !payload.isEmpty, !entries.isEmpty else { return nil }
            var targets: [DeviceTarget] = []
            var identifiers: Set<String> = []
            var total: Int64 = 0
            for entry in entries {
                let fields = entry.split(separator: "=", omittingEmptySubsequences: false)
                guard fields.count == 2 else { return nil }
                let udid = String(fields[0])
                let encodedSize = String(fields[1])
                guard isValidPayloadIdentifier(udid), identifiers.insert(udid).inserted,
                      let size = Int64(encodedSize), size >= 0,
                      encodedSize == String(size)
                else { return nil }
                let (nextTotal, overflow) = total.addingReportingOverflow(size)
                guard !overflow else { return nil }
                total = nextTotal
                targets.append(DeviceTarget(udid: udid, expectedSize: size))
            }
            guard total == item.size else { return nil }
            return DeviceGroup(path: item.path, totalExpectedSize: item.size, targets: targets)
        }

        let legacyPrefix = "devices:"
        guard subcategory.hasPrefix(legacyPrefix) else { return nil }
        let payload = String(subcategory.dropFirst(legacyPrefix.count))
        let identifiers = payload.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard !payload.isEmpty, !identifiers.isEmpty,
              identifiers.allSatisfy(isValidPayloadIdentifier),
              Set(identifiers).count == identifiers.count
        else { return nil }
        return DeviceGroup(
            path: item.path,
            totalExpectedSize: item.size,
            targets: identifiers.map { DeviceTarget(udid: $0, expectedSize: nil) }
        )
    }

    private static func isValidPayloadIdentifier(_ identifier: String) -> Bool {
        !identifier.isEmpty
            && identifier == identifier.trimmingCharacters(in: .whitespacesAndNewlines)
            && !identifier.contains(",")
            && !identifier.contains("=")
    }

    private static func int64Value(_ value: Any) -> Int64? {
        if let number = value as? NSNumber,
           CFGetTypeID(number) == CFBooleanGetTypeID() {
            return nil
        }
        if let value = value as? Int64 { return value }
        if let value = value as? Int { return Int64(value) }
        return nil
    }

    private static func invalidPayloadFailure(path: String, expectedSize: Int64 = 0) -> FailedItem {
        FailedItem(
            path: path,
            error: "无效或不一致的模拟器清理负载",
            reason: .unsafeTarget,
            expectedSize: expectedSize
        )
    }

    private static func deviceVerificationFailures(
        group: DeviceGroup,
        message: String
    ) -> [FailedItem] {
        if group.hasExactSizes {
            return group.targets.map {
                verificationFailure(
                    path: "device:\($0.udid)",
                    message: message,
                    expectedSize: $0.expectedSize ?? 0
                )
            }
        }
        return [verificationFailure(
            path: group.path,
            message: message,
            expectedSize: group.totalExpectedSize
        )]
    }

    private static func verificationFailure(
        path: String,
        message: String,
        expectedSize: Int64 = 0
    ) -> FailedItem {
        FailedItem(
            path: path,
            error: message,
            reason: .unknown,
            expectedSize: expectedSize
        )
    }

    private func parseVersionString(from runtime: String) -> String {
        let parts = runtime.split(separator: ".")
        guard let last = parts.last else { return runtime }
        return last.replacingOccurrences(of: "iOS-", with: "")
            .replacingOccurrences(of: "-", with: ".")
    }
}

extension IOSSimulatorsModule: @unchecked Sendable {}

struct SemanticVersion: Comparable, Equatable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int

    init?(_ string: String) {
        let parts = string.split(separator: ".").compactMap { Int($0) }
        guard parts.count >= 2 else { return nil }
        self.major = parts[0]
        self.minor = parts[1]
        self.patch = parts.count >= 3 ? parts[2] : 0
    }

    var description: String {
        patch > 0 ? "\(major).\(minor).\(patch)" : "\(major).\(minor)"
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}
