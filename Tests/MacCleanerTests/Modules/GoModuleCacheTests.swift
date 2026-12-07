import Foundation
import Testing
@testable import MacCleanerCore

/// M3 Go 模块缓存：整目录条目、`go env GOMODCACHE` 路径来源与清理方式（A3.2、A3.3）。
@Suite("Go 模块缓存")
struct GoModuleCacheTests {
    private static let payload = Data(repeating: 0xAB, count: 64 * 1024)

    /// 构造 Go 模块缓存夹具：下载缓存 + 解压后的只读模块目录（目录 0555、文件 0444）。
    private func makeGoHome(readOnlyModules: Bool) throws -> TemporaryHome {
        let home = try TemporaryHome.fixture()
        let fm = FileManager.default
        let download = home.path("go/pkg/mod/cache/download/example.com/a/@v")
        let module = home.path("go/pkg/mod/github.com/x/y@v1.0.0")
        try fm.createDirectory(atPath: download, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: "\(module)/sub", withIntermediateDirectories: true)
        try Self.payload.write(to: URL(fileURLWithPath: "\(download)/v1.0.0.zip"))
        try Self.payload.write(to: URL(fileURLWithPath: "\(module)/sub/y.go"))
        try Self.payload.write(to: URL(fileURLWithPath: "\(module)/go.mod"))
        if readOnlyModules {
            for file in ["\(module)/sub/y.go", "\(module)/go.mod"] {
                try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file)
            }
            for dir in ["\(module)/sub", module] {
                try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir)
            }
        }
        return home
    }

    /// 恢复写权限后删除夹具，避免只读目录残留在临时目录。
    private func removeRestoringPermissions(_ home: TemporaryHome) {
        if let enumerator = FileManager.default.enumerator(atPath: home.path) {
            for case let relative as String in enumerator {
                chmod(home.path(relative), 0o755)
            }
        }
        home.remove()
    }

    private func goItems(_ result: ScanResult) -> [CleanableItem] {
        result.items.filter { $0.subcategory == "go" && $0.displayName != "Go 构建缓存" }
    }

    private func unavailableGo() -> MockShellExecutor {
        let shell = MockShellExecutor()
        shell.setResponse(for: "go env GOMODCACHE", stderr: "env: go: No such file or directory", exitCode: 127)
        return shell
    }

    @Test("A3.2 产出一条覆盖整个 ~/go/pkg/mod 的条目，大小包含 cache 与解压后的模块")
    func singleEntryCoversWholeModuleCache() async throws {
        let home = try makeGoHome(readOnlyModules: false)
        defer { removeRestoringPermissions(home) }
        let module = DeveloperCachesModule(
            homeDirectory: home.url, homebrewCellarPaths: [], shell: unavailableGo()
        )

        let result = try await module.scan(context: moduleScanContext(for: module))
        let items = goItems(result)

        #expect(items.map(\.path) == [home.path("go/pkg/mod")])
        // 三个 64 KB 文件：cache 下一个、解压模块下两个
        #expect((items.first?.size ?? 0) >= 3 * Int64(Self.payload.count))
        #expect(module.directorySizeRoots.contains(home.path("go/pkg/mod")))
        #expect(!module.directorySizeRoots.contains(home.path("go/pkg/mod/cache")))
    }

    @Test("A3.2 go 可用时路径取 go env GOMODCACHE")
    func pathComesFromGoEnv() async throws {
        let home = try makeGoHome(readOnlyModules: false)
        defer { removeRestoringPermissions(home) }
        let custom = home.path("tools/custom-modcache")
        try FileManager.default.createDirectory(atPath: "\(custom)/cache/download", withIntermediateDirectories: true)
        try Self.payload.write(to: URL(fileURLWithPath: "\(custom)/cache/download/blob"))
        let shell = MockShellExecutor()
        shell.setResponse(for: "go env GOMODCACHE", stdout: "\(custom)\n")
        let module = DeveloperCachesModule(homeDirectory: home.url, homebrewCellarPaths: [], shell: shell)

        let result = try await module.scan(context: moduleScanContext(for: module))

        #expect(goItems(result).map(\.path) == [custom])
    }

    @Test("A3.3 go 可用时清理调用 go clean -modcache 恰好一次")
    func cleanUsesGoCleanWhenAvailable() async throws {
        let home = try makeGoHome(readOnlyModules: true)
        defer { removeRestoringPermissions(home) }
        let modcache = home.path("go/pkg/mod")
        let shell = MockShellExecutor()
        shell.setResponse(for: "go env GOMODCACHE", stdout: "\(modcache)\n")
        shell.setResponse(for: "go clean -modcache")
        let module = DeveloperCachesModule(homeDirectory: home.url, homebrewCellarPaths: [], shell: shell)
        let items = goItems(try await module.scan(context: moduleScanContext(for: module)))
        #expect(items.count == 1)

        let report = try await module.clean(items: items, dryRun: false)

        let cleanCalls = shell.executedCommands.filter { $0.command == "go" && $0.arguments == ["clean", "-modcache"] }
        #expect(cleanCalls.count == 1)
        #expect(report.failedItems.isEmpty)
        #expect(report.deletedItems.map(\.path) == [modcache])
        #expect(shell.unmatchedCommands.isEmpty)
    }

    @Test("A3.3 dry-run 不调用 go clean")
    func dryRunDoesNotInvokeGoClean() async throws {
        let home = try makeGoHome(readOnlyModules: false)
        defer { removeRestoringPermissions(home) }
        let modcache = home.path("go/pkg/mod")
        let shell = MockShellExecutor()
        shell.setResponse(for: "go env GOMODCACHE", stdout: "\(modcache)\n")
        let module = DeveloperCachesModule(homeDirectory: home.url, homebrewCellarPaths: [], shell: shell)
        let items = goItems(try await module.scan(context: moduleScanContext(for: module)))

        let report = try await module.clean(items: items, dryRun: true)

        #expect(!shell.executedCommands.contains { $0.arguments.first == "clean" })
        #expect(report.deletedItems.map(\.path) == [modcache])
        #expect(FileManager.default.fileExists(atPath: modcache))
    }

    @Test("A3.3 GOMODCACHE 在扫描后变化时拒绝调用 go clean")
    func goCleanRejectedWhenModcacheMoved() async throws {
        let home = try makeGoHome(readOnlyModules: false)
        defer { removeRestoringPermissions(home) }
        let modcache = home.path("go/pkg/mod")
        let shell = MockShellExecutor()
        shell.setResponses(for: "go env GOMODCACHE", [
            ShellOutput(stdout: "\(modcache)\n", stderr: "", exitCode: 0),
            ShellOutput(stdout: "/somewhere/else\n", stderr: "", exitCode: 0),
        ])
        let module = DeveloperCachesModule(homeDirectory: home.url, homebrewCellarPaths: [], shell: shell)
        let items = goItems(try await module.scan(context: moduleScanContext(for: module)))

        let report = try await module.clean(items: items, dryRun: false)

        #expect(!shell.executedCommands.contains { $0.arguments.first == "clean" })
        #expect(report.failedItems.map(\.reason) == [.unsafeTarget])
        #expect(FileManager.default.fileExists(atPath: modcache))
    }

    @Test("A3.3 go 不可用时含只读目录（0555）的模块缓存能被完整删除")
    func readOnlyModuleCacheDeletedWithoutGo() async throws {
        let home = try makeGoHome(readOnlyModules: true)
        defer { removeRestoringPermissions(home) }
        let modcache = home.path("go/pkg/mod")
        let shell = unavailableGo()
        let module = DeveloperCachesModule(homeDirectory: home.url, homebrewCellarPaths: [], shell: shell)
        let items = goItems(try await module.scan(context: moduleScanContext(for: module)))
        #expect(items.map(\.path) == [modcache])

        let report = try await module.clean(items: items, dryRun: false)

        #expect(report.failedItems.isEmpty, "\(report.failedItems.map(\.error))")
        #expect(report.successCount == 1)
        #expect(!FileManager.default.fileExists(atPath: modcache))
        #expect(FileManager.default.fileExists(atPath: home.path("go/pkg")))
        #expect(!shell.executedCommands.contains { $0.arguments.first == "clean" })
    }

    @Test("替代主目录且未注入执行器时不调用真实 go（隔离运行按不可用处理）")
    func isolatedHomeNeverRunsRealGo() async throws {
        let home = try makeGoHome(readOnlyModules: false)
        defer { removeRestoringPermissions(home) }
        let registryModule = ModuleRegistry.allModules(homeDirectory: home.url)
            .first { $0.identifier == .developerCaches }
        let module = try #require(registryModule)

        let result = try await module.scan(context: moduleScanContext(for: module))

        // 真实 go 会返回真实主目录下的 GOMODCACHE；隔离运行只能看到夹具路径。
        #expect(goItems(result).map(\.path) == [home.path("go/pkg/mod")])
    }
}
