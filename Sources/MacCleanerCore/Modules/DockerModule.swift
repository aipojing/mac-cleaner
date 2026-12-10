import Darwin
import Foundation

public struct DockerModule: CleanerModule {
    public let identifier = ModuleIdentifier.docker
    public let displayName = "Docker"
    public let description = "容器运行时（Docker Desktop、Colima、OrbStack）的构建缓存、镜像、容器和缓存文件"

    private let scanner = DiskScanner()
    private let home: String
    private let shell: ShellExecutor
    private let identityProvider: any FileIdentityProviding
    private let toolLocator: any ContainerToolLocating
    private let scanCommandTimeout: Duration

    /// 扫描类 docker 命令（`context ls`、`system df`）的默认时限。
    public static let defaultScanCommandTimeout: Duration = .seconds(15)

    /// - Parameters:
    ///   - shell: 外部命令执行器。nil 时：真实主目录用 `ProcessRunner`，
    ///     替代主目录（隔离运行）按命令不可用处理。
    ///   - toolLocator: docker / colima 定位。nil 时：真实主目录按 PATH 与常见
    ///     安装位置查找，替代主目录视为未安装。
    ///   - scanCommandTimeout: 扫描类命令的时限；prune 等清理命令不受此限制。
    public init(
        homeDirectory: URL? = nil,
        shell: ShellExecutor? = nil,
        identityProvider: any FileIdentityProviding = POSIXFileIdentityProvider(),
        toolLocator: (any ContainerToolLocating)? = nil,
        scanCommandTimeout: Duration = DockerModule.defaultScanCommandTimeout
    ) {
        self.scanCommandTimeout = scanCommandTimeout
        let isolated = homeDirectory != nil
        self.home = homeDirectory?.path ?? DiskScanner.homeDirectory
        self.shell = shell ?? (isolated ? UnavailableShellExecutor() : ProcessRunner())
        self.identityProvider = identityProvider
        self.toolLocator = toolLocator ?? (isolated
            ? StaticContainerToolLocator(docker: nil, colima: nil)
            : SystemContainerToolLocator(home: DiskScanner.homeDirectory))
    }

    /// docker 可执行，或存在任一运行时的数据目录。
    public func isAvailable() -> Bool {
        let runtimeDirectories = [
            "\(home)/Library/Containers/com.docker.docker",
            "\(home)/.colima",
            "\(home)/.orbstack",
        ]
        return toolLocator.dockerExecutable != nil
            || runtimeDirectories.contains { scanner.directoryExists(at: $0) }
    }

    public var directorySizeRoots: [String] {
        [
            "\(home)/.docker/buildx",
            "\(home)/Library/Caches/com.docker.docker",
            "\(home)/Library/Caches/Docker",
            "\(home)/Library/Containers/com.docker.docker/Data/log",
        ]
    }

    /// 稀疏虚拟磁盘按已分配块计，避免把逻辑大小当成可回收空间。
    private func allocatedBytes(at path: String) -> Int64 {
        var info = stat()
        guard lstat(path, &info) == 0 else { return 0 }
        return max(0, Int64(info.st_blocks)) * 512
    }

    public func scan(context: ScanContext) async throws -> ScanResult {
        let start = Date()

        // 顺序型模块：整个元数据读取过程占用一个文件任务许可。
        return try await context.fileTaskLimiter.withPermit {
        var items: [CleanableItem] = []

        // Docker Desktop 数据目录（包含虚拟磁盘镜像）
        let dataPath = "\(home)/Library/Containers/com.docker.docker/Data"
        if scanner.directoryExists(at: dataPath) {
            // Docker.raw / Docker.qcow2 虚拟磁盘
            let vmPaths = [
                "\(dataPath)/vms/0/data/Docker.raw",
                "\(dataPath)/vms/0/data/Docker.qcow2",
            ]
            for vmPath in vmPaths {
                if scanner.fileExists(at: vmPath) {
                    let size = allocatedBytes(at: vmPath)
                    if size > 0 {
                        items.append(CleanableItem(
                            path: vmPath,
                            displayName: "Docker 虚拟磁盘（仅展示，请在 Docker Desktop → Settings → Resources 中回收）",
                            size: size,
                            category: .docker,
                            subcategory: "disk-image",
                            evidenceTags: ["container", "docker", ContainerRuntimeItem.informationalTag]
                        ))
                    }
                }
            }
        }

        // Docker 构建缓存（buildx）。不扫描 ~/.docker/contexts：
        // contexts 包含用户配置的 context 元数据，不是纯缓存，删除风险过高。
        let buildCachePaths = [
            "\(home)/.docker/buildx",
        ]
        for path in buildCachePaths {
            guard scanner.directoryExists(at: path) else { continue }
            let size = try await context.directoryMeasurement(at: path).allocatedBytes
            guard size > 0 else { continue }
            let name = (path as NSString).lastPathComponent
            items.append(CleanableItem(
                path: path,
                displayName: "Docker \(name)",
                size: size,
                category: .docker,
                subcategory: "build-cache",
                evidenceTags: ["cache", "container", "docker"]
            ))
        }

        // Docker Desktop 应用缓存
        let cachesPaths = [
            "\(home)/Library/Caches/com.docker.docker",
            "\(home)/Library/Caches/Docker",
        ]
        for path in cachesPaths {
            guard scanner.directoryExists(at: path) else { continue }
            let size = try await context.directoryMeasurement(at: path).allocatedBytes
            guard size > 100_000 else { continue } // 忽略几乎为空的缓存目录
            items.append(CleanableItem(
                path: path,
                displayName: "Docker 应用缓存",
                size: size,
                category: .docker,
                subcategory: "app-cache",
                evidenceTags: ["cache", "container", "docker"]
            ))
        }

        // Docker 日志（daemon.json 是配置文件，不是日志，不能删）
        let logPaths = [
            "\(home)/Library/Containers/com.docker.docker/Data/log",
        ]
        for path in logPaths {
            guard scanner.directoryExists(at: path) || scanner.fileExists(at: path) else { continue }
            let size: Int64
            if scanner.directoryExists(at: path) {
                size = try await context.directoryMeasurement(at: path).allocatedBytes
            } else {
                let attrs = try? FileManager.default.attributesOfItem(atPath: path)
                size = attrs?[.size] as? Int64 ?? 0
            }
            guard size > 0 else { continue }
            items.append(CleanableItem(
                path: path,
                displayName: "Docker 日志",
                size: size,
                category: .docker,
                subcategory: "logs",
                evidenceTags: ["cache", "container", "docker"]
            ))
        }

        let fileItems = await context.recordIdentities(of: items)
        let runtime = try await ContainerRuntimeScanner(
            shell: shell,
            docker: toolLocator.dockerExecutable,
            commandTimeout: scanCommandTimeout
        ).scan()
        return ScanResult(
            module: .docker,
            items: fileItems + runtime.items,
            scanDuration: Date().timeIntervalSince(start),
            issues: runtime.issues
        )
        }
    }

    public func clean(items: [CleanableItem], dryRun: Bool) async throws -> CleanupReport {
        // 容器运行时虚拟条目走 docker prune；虚拟磁盘不能直接删除；其他文件用 Deleter
        let runtimeItems = items.filter(Self.isRuntimeItem)
        let diskImages = items.filter { $0.subcategory == "disk-image" }
        let regularItems = items.filter { $0.subcategory != "disk-image" && !Self.isRuntimeItem($0) }

        let runtime = await ContainerRuntimeCleaner(
            shell: shell,
            docker: toolLocator.dockerExecutable,
            colima: toolLocator.colimaExecutable,
            home: home
        ).clean(items: runtimeItems, dryRun: dryRun)
        var allDeleted: [CleanedItem] = runtime.deleted
        var allFailed: [FailedItem] = runtime.failed

        // 常规文件删除
        if !regularItems.isEmpty {
            let report = Deleter(
                policyCatalog: DeletionPolicyCatalog(home: home),
                identityProvider: identityProvider
            ).delete(
                items: regularItems, module: .docker,
                dryRun: dryRun, useTrash: false
            )
            allDeleted.append(contentsOf: report.deletedItems)
            allFailed.append(contentsOf: report.failedItems)
        }

        // 虚拟磁盘通过提示用户在 Docker Desktop 中处理
        for item in diskImages {
            if dryRun {
                allDeleted.append(.previewed(path: item.path, expectedSize: item.size))
            } else {
                allFailed.append(FailedItem(
                    path: item.path,
                    error: "Docker 虚拟磁盘需在 Docker Desktop → Settings → Resources 中清理",
                    reason: .unknown,
                    expectedSize: item.size
                ))
            }
        }

        return CleanupReport(
            module: .docker,
            deletedItems: allDeleted,
            failedItems: allFailed,
            dryRun: dryRun,
            notes: runtime.notes
        )
    }

    private static func isRuntimeItem(_ item: CleanableItem) -> Bool {
        item.path.hasPrefix(ContainerRuntimeItem.scheme)
    }
}
