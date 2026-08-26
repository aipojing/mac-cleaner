import Foundation

public struct ModuleRegistry {
    public static func allModules(
        largeFileMinimumAllocatedSize: Int64 = LargeFileScannerModule.defaultMinimumAllocatedSize,
        homeDirectory: URL? = nil
    ) -> [any CleanerModule] {
        let developerModule: any CleanerModule
        let androidModule: any CleanerModule
        if let homeDirectory {
            // 隔离运行（例如 CLI 集成测试）不应触达系统 Cellar
            // 或继承的 Android SDK 环境根。
            developerModule = DeveloperCachesModule(
                homeDirectory: homeDirectory,
                homebrewCellarPaths: []
            )
            androidModule = AndroidSDKModule(homeDirectory: homeDirectory, environment: [:])
        } else {
            developerModule = DeveloperCachesModule()
            androidModule = AndroidSDKModule()
        }

        return [
            developerModule,
            IOSSimulatorsModule(homeDirectory: homeDirectory),
            XcodeModule(homeDirectory: homeDirectory),
            AIToolCachesModule(homeDirectory: homeDirectory),
            ApplicationCachesModule(homeDirectory: homeDirectory),
            DockerModule(homeDirectory: homeDirectory),
            SystemLogsModule(homeDirectory: homeDirectory),
            androidModule,
            LargeFileScannerModule(
                scanRoot: homeDirectory?.path ?? DiskScanner.homeDirectory,
                minAllocatedSize: largeFileMinimumAllocatedSize
            ),
        ]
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
        homeDirectory: URL? = nil
    ) -> [any CleanerModule] {
        let idSet = Set(ids)
        return allModules(
            largeFileMinimumAllocatedSize: largeFileMinimumAllocatedSize,
            homeDirectory: homeDirectory
        )
            .filter { idSet.contains($0.identifier) }
    }
}
