import Foundation

public struct XcodeModule: CleanerModule {
    public let identifier = ModuleIdentifier.xcode
    public let displayName = "Xcode"
    public let description = "DerivedData/Archives/DeviceSupport"

    private let scanner = DiskScanner()
    private let home: String
    private let identityProvider: any FileIdentityProviding

    public init(
        homeDirectory: URL? = nil,
        identityProvider: any FileIdentityProviding = POSIXFileIdentityProvider()
    ) {
        self.home = homeDirectory?.path ?? DiskScanner.homeDirectory
        self.identityProvider = identityProvider
    }

    public var directorySizeRoots: [String] {
        derivedDataDirectories()
            + archiveDirectories()
            + deviceSupportDirectories()
            + [coreSimulatorCachesPath]
    }

    public func isAvailable() -> Bool {
        scanner.directoryExists(at: "\(home)/Library/Developer/Xcode")
    }

    public func scan(context: ScanContext) async throws -> ScanResult {
        let start = Date()
        let limiter = context.fileTaskLimiter

        let xcode = "\(home)/Library/Developer/Xcode"
        let outcomes = await withTaskGroup(of: SubscanOutcome.self) { group in
            group.addTask {
                await SubscanSupport.run(root: "\(xcode)/DerivedData", limiter: limiter) {
                    try await self.scanDerivedData(context: context)
                }
            }
            group.addTask {
                await SubscanSupport.run(root: "\(xcode)/Archives", limiter: limiter) {
                    try await self.scanArchives(context: context)
                }
            }
            group.addTask {
                await SubscanSupport.run(root: "\(xcode)/iOS DeviceSupport", limiter: limiter) {
                    try await self.scanDeviceSupport(context: context)
                }
            }
            group.addTask {
                await SubscanSupport.run(root: self.coreSimulatorCachesPath, limiter: limiter) {
                    try await self.scanCoreSimulatorCaches(context: context)
                }
            }

            var all: [SubscanOutcome] = []
            for await outcome in group {
                all.append(outcome)
            }
            return all
        }

        // 任一子扫描被取消时传播取消，不输出残缺结果；其他错误已记入 issues。
        let merged = try SubscanSupport.combine(outcomes)

        return ScanResult(
            module: .xcode,
            items: await context.recordIdentities(of: merged.items),
            scanDuration: Date().timeIntervalSince(start),
            issues: merged.issues.sorted { $0.path < $1.path }
        )
    }

    private var coreSimulatorCachesPath: String {
        "\(home)/Library/Developer/CoreSimulator/Caches"
    }

    private func scanDerivedData(context: ScanContext) async throws -> SubscanOutcome {
        let derivedDataPath = "\(home)/Library/Developer/Xcode/DerivedData"
        guard scanner.directoryExists(at: derivedDataPath) else { return SubscanOutcome() }

        let fm = FileManager.default
        let listing = SubscanOutcome(issues: [SubscanSupport.listingIssue(at: derivedDataPath)].compactMap { $0 })
        let measured = try await SubscanSupport.measuredItems(derivedDataDirectories(), context: context) { dir, size in
            let dirName = (dir as NSString).lastPathComponent
            // 解析 info.plist 获取项目名称
            let projectName = parseProjectName(derivedDataDir: dir, fm: fm) ?? dirName
            let lastAccessed = lastAccessDate(at: dir, fm: fm)
            let daysSinceAccess = lastAccessed.map {
                Calendar.current.dateComponents([.day], from: $0, to: Date()).day ?? 0
            } ?? 0

            let staleHint = daysSinceAccess > 30 ? " (>\(daysSinceAccess)天未访问)" : ""

            return CleanableItem(
                path: dir,
                displayName: "\(projectName)\(staleHint)",
                size: size,
                category: .xcode,
                subcategory: "derived-data",
                evidenceTags: ["cache", "developer-tool", "xcode"]
            )
        }
        return listing.appending(measured)
    }

    private func derivedDataDirectories() -> [String] {
        scanner.subdirectories(at: "\(home)/Library/Developer/Xcode/DerivedData")
            .filter { ($0 as NSString).lastPathComponent != "ModuleCache.noindex" }
    }

    /// 从 DerivedData 子目录的 info.plist 解析项目路径
    private func parseProjectName(derivedDataDir: String, fm: FileManager) -> String? {
        let plistPath = (derivedDataDir as NSString).appendingPathComponent("info.plist")
        guard let data = fm.contents(atPath: plistPath),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let workspacePath = plist["WorkspacePath"] as? String
        else { return nil }

        // 从 WorkspacePath 提取项目名
        let filename = (workspacePath as NSString).lastPathComponent
        return (filename as NSString).deletingPathExtension
    }

    private func lastAccessDate(at path: String, fm: FileManager) -> Date? {
        let attrs = try? fm.attributesOfItem(atPath: path)
        return attrs?[.modificationDate] as? Date
    }

    private func scanArchives(context: ScanContext) async throws -> SubscanOutcome {
        let archivesPath = "\(home)/Library/Developer/Xcode/Archives"
        guard scanner.directoryExists(at: archivesPath) else { return SubscanOutcome() }

        let listing = SubscanOutcome(issues: [SubscanSupport.listingIssue(at: archivesPath)].compactMap { $0 })
        let measured = try await SubscanSupport.measuredItems(archiveDirectories(), context: context) { dir, size in
            CleanableItem(
                path: dir,
                displayName: "Archives/\((dir as NSString).lastPathComponent)",
                size: size,
                category: .xcode,
                subcategory: "archives",
                evidenceTags: ["cache", "developer-tool", "xcode"]
            )
        }
        return listing.appending(measured)
    }

    private func archiveDirectories() -> [String] {
        scanner.subdirectories(at: "\(home)/Library/Developer/Xcode/Archives")
    }

    private func scanDeviceSupport(context: ScanContext) async throws -> SubscanOutcome {
        let deviceSupportPath = "\(home)/Library/Developer/Xcode/iOS DeviceSupport"
        guard scanner.directoryExists(at: deviceSupportPath) else { return SubscanOutcome() }

        let listing = SubscanOutcome(issues: [SubscanSupport.listingIssue(at: deviceSupportPath)].compactMap { $0 })
        let measured = try await SubscanSupport.measuredItems(deviceSupportDirectories(), context: context) { dir, size in
            let name = (dir as NSString).lastPathComponent
            // 目录名格式如 "18.3.2 (22G5027e)" 或 "17.5 (21F79)"
            let majorMinor = extractMajorMinor(from: name) ?? name
            return CleanableItem(
                path: dir,
                displayName: "DeviceSupport/iOS \(majorMinor)",
                size: size,
                category: .xcode,
                subcategory: "device-support",
                evidenceTags: ["cache", "developer-tool", "xcode"]
            )
        }
        return listing.appending(measured)
    }

    private func deviceSupportDirectories() -> [String] {
        scanner.subdirectories(at: "\(home)/Library/Developer/Xcode/iOS DeviceSupport")
    }

    /// 从 DeviceSupport 目录名提取 iOS 主版本号
    private func extractMajorMinor(from name: String) -> String? {
        // "18.3.2 (22G5027e)" → "18.3"
        let parts = name.split(separator: " ").first?.split(separator: ".") ?? []
        guard parts.count >= 2,
              let _ = Int(parts[0]),
              let _ = Int(parts[1])
        else { return nil }
        return "\(parts[0]).\(parts[1])"
    }

    private func scanCoreSimulatorCaches(context: ScanContext) async throws -> SubscanOutcome {
        try await SubscanSupport.measuredItems([coreSimulatorCachesPath], context: context) { path, size in
            CleanableItem(
                path: path,
                displayName: "CoreSimulator/Caches",
                size: size,
                category: .xcode,
                subcategory: "simulator-cache",
                evidenceTags: ["cache", "developer-tool", "xcode"]
            )
        }
    }

    public func clean(items: [CleanableItem], dryRun: Bool) async throws -> CleanupReport {
        Deleter(policyCatalog: DeletionPolicyCatalog(home: home), identityProvider: identityProvider)
            .delete(items: items, module: .xcode, dryRun: dryRun, useTrash: false)
    }
}
