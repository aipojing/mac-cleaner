import Foundation

public struct ModuleRegistry {
    /// - Parameters:
    ///   - projectRoots: 项目构建产物扫描根覆盖（命令行 `--project-root`）；nil 时读取配置。
    ///   - projectIncrementalMinimumSize: Rust incremental 子条目阈值（默认 1 GB）。
    public static func allModules(
        largeFileMinimumAllocatedSize: Int64 = LargeFileScannerModule.defaultMinimumAllocatedSize,
        homeDirectory: URL? = nil,
        projectRoots: [String]? = nil,
        projectIncrementalMinimumSize: Int64 = ProjectArtifactsModule.defaultMinimumIncrementalSize
    ) -> [any CleanerModule] {
        let applicationCatalogStore: ApplicationCatalogStore
        if let homeDirectory {
            applicationCatalogStore = ApplicationCatalogStore(roots: [
                homeDirectory.appendingPathComponent("Applications", isDirectory: true).path,
            ])
        } else {
            applicationCatalogStore = ApplicationCatalogStore()
        }
        let developerModule: any CleanerModule
        let androidModule: any CleanerModule
        if let homeDirectory {
            // 隔离运行（例如 CLI 集成测试）不应触达系统 Cellar、
            // 真实 go 环境（GOMODCACHE）或继承的 Android SDK 环境根。
            developerModule = DeveloperCachesModule(
                homeDirectory: homeDirectory,
                homebrewCellarPaths: [],
                shell: UnavailableShellExecutor()
            )
            androidModule = AndroidSDKModule(homeDirectory: homeDirectory, environment: [:])
        } else {
            developerModule = DeveloperCachesModule()
            androidModule = AndroidSDKModule()
        }

        var modules: [any CleanerModule] = [developerModule]
        if homeDirectory == nil {
            // iOS 模拟器的扫描范围由系统 simctl 返回，无法用替代 home
            // 形成文件系统隔离；隔离运行中不注册这个系统级模块。
            modules.append(IOSSimulatorsModule())
        }
        modules.append(contentsOf: [
            XcodeModule(homeDirectory: homeDirectory),
            AIToolCachesModule(homeDirectory: homeDirectory),
            ApplicationCachesModule(
                catalogStore: applicationCatalogStore,
                homeDirectory: homeDirectory
            ),
            DockerModule(homeDirectory: homeDirectory),
            SystemLogsModule(homeDirectory: homeDirectory),
            androidModule,
            ProjectArtifactsModule(
                homeDirectory: homeDirectory,
                rootOverrides: projectRoots,
                minimumIncrementalSize: projectIncrementalMinimumSize
            ),
            LargeFileScannerModule(
                scanRoot: homeDirectory?.path ?? DiskScanner.homeDirectory,
                minAllocatedSize: largeFileMinimumAllocatedSize,
                homeDirectory: homeDirectory?.path
            ),
        ])
        return modules
    }

    public static func availableModules() -> [any CleanerModule] {
        allModules().filter { $0.isAvailable() }
    }

    public static func module(for id: ModuleIdentifier) -> (any CleanerModule)? {
        allModules().first { $0.identifier == id }
    }

    public static func modules(
        for ids: [ModuleIdentifier],
        largeFileMinimumAllocatedSize: Int64 = LargeFileScannerModule.defaultMinimumAllocatedSize,
        homeDirectory: URL? = nil,
        projectRoots: [String]? = nil,
        projectIncrementalMinimumSize: Int64 = ProjectArtifactsModule.defaultMinimumIncrementalSize
    ) -> [any CleanerModule] {
        let idSet = Set(ids)
        return allModules(
            largeFileMinimumAllocatedSize: largeFileMinimumAllocatedSize,
            homeDirectory: homeDirectory,
            projectRoots: projectRoots,
            projectIncrementalMinimumSize: projectIncrementalMinimumSize
        )
            .filter { idSet.contains($0.identifier) }
    }
}
