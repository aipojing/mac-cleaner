import Testing
@testable import MacCleanerCore

@Suite("Module registry large-file configuration")
struct ModuleRegistryLargeFileConfigurationTests {
    @Test("大文件模块会接收调用方指定的最小占用阈值")
    func passesCustomLargeFileThresholdToScanner() {
        let threshold: Int64 = 200 * 1024 * 1024
        let modules = ModuleRegistry.modules(
            for: [.largeFiles],
            largeFileMinimumAllocatedSize: threshold
        )

        let scanner = modules.first as? LargeFileScannerModule
        #expect(scanner?.minimumAllocatedSize == threshold)
    }

    @Test("隔离 home 不注册可访问系统 simctl 路径的模块")
    func isolatedHomeExcludesSystemSimulatorModule() throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }

        let requested = ModuleRegistry.modules(
            for: [.iosSimulators],
            homeDirectory: home.url
        )
        let allModules = ModuleRegistry.allModules(homeDirectory: home.url)

        // 隔离模式没有 simulator 实例，因而无法调用真实 xcrun，
        // 也无法从 simctl JSON 引入临时 home 外的候选或 fallback 路径。
        #expect(requested.isEmpty)
        #expect(!allModules.contains { $0.identifier == .iosSimulators })
        #expect(
            allModules
                .flatMap(\.directorySizeRoots)
                .allSatisfy { $0.hasPrefix(home.url.path + "/") }
        )
        #expect(ModuleRegistry.module(for: .iosSimulators) is IOSSimulatorsModule)
    }

    @Test("隔离 home 的应用缓存 catalog 不访问系统 Applications")
    func isolatedApplicationCacheCatalogUsesIsolatedApplicationsRoot() async throws {
        let home = try TemporaryHome.fixture(files: [
            "Library/Caches/com.example.isolated/payload": "cache",
        ])
        defer { home.remove() }

        let module = try #require(
            ModuleRegistry.modules(
                for: [.applicationCaches],
                homeDirectory: home.url
            ).first as? ApplicationCachesModule
        )
        let result = try await module.scan(context: moduleRegistryScanContext(for: module))

        #expect(result.items.count == 1)
        #expect(result.items.first?.path == home.path("Library/Caches/com.example.isolated"))
        #expect(result.items.first?.displayName == "com.example.isolated")
        #expect(result.items.first?.evidenceTags.contains("unknown") == true)
    }
}

private func moduleRegistryScanContext(for module: any CleanerModule) -> ScanContext {
    ScanContext(traversalStore: TraversalSnapshotStore(roots: module.directorySizeRoots))
}
