import Foundation
import Testing
@testable import MacCleanerCore

/// Go 模块缓存加固：`go clean -modcache` 删除的是 GOMODCACHE 指向的整个目录，
/// 不经过 `DeletionGuard`。GOMODCACHE 被设成主目录、主目录第一层的普通目录、
/// 受保护子树，或者目录里没有 `cache/download` 时，扫描不产出条目并记一条问题，
/// 清理记为 `unsafeTarget` 失败且不调用 `go clean`。
@Suite("Go 模块缓存安全校验")
struct GoModuleCacheSafetyTests {
    private static let payload = Data(repeating: 0xCD, count: 16 * 1024)

    private func makeHome() throws -> TemporaryHome {
        let home = try TemporaryHome.fixture()
        let documents = home.path("Documents")
        try FileManager.default.createDirectory(atPath: documents, withIntermediateDirectories: true)
        try Self.payload.write(to: URL(fileURLWithPath: "\(documents)/thesis.txt"))
        try Self.payload.write(to: URL(fileURLWithPath: home.path("notes.txt")))
        return home
    }

    private func shell(gomodcache: String) -> MockShellExecutor {
        let shell = MockShellExecutor()
        shell.setResponse(for: "go env GOMODCACHE", stdout: "\(gomodcache)\n")
        shell.setResponse(for: "go clean -modcache")
        return shell
    }

    private func goModuleItems(_ result: ScanResult) -> [CleanableItem] {
        result.items.filter { $0.evidenceTags.contains(GoModuleCache.evidenceTag) }
    }

    /// 清理入口只认带 go-module-cache 标签的条目；这里直接构造指向危险路径的条目，
    /// 模拟“扫描后 GOMODCACHE 被改”或旧版本扫描结果。
    private func goItem(path: String) -> CleanableItem {
        CleanableItem(
            path: path,
            displayName: "Go 模块缓存",
            size: Int64(Self.payload.count),
            category: .developerCaches,
            subcategory: "go",
            evidenceTags: ["cache", GoModuleCache.evidenceTag]
        )
    }

    private func goCleanCalls(_ shell: MockShellExecutor) -> Int {
        shell.executedCommands.filter { $0.command == "go" && $0.arguments == ["clean", "-modcache"] }.count
    }

    private func expectRejected(gomodcache: String, home: TemporaryHome) async throws {
        let shell = shell(gomodcache: gomodcache)
        let module = DeveloperCachesModule(homeDirectory: home.url, homebrewCellarPaths: [], shell: shell)

        let result = try await module.scan(context: moduleScanContext(for: module))
        #expect(goModuleItems(result).isEmpty)
        let issue = result.issues.first { $0.path == gomodcache }
        #expect(issue?.reason == .unsafeLocation)

        let report = try await module.clean(items: [goItem(path: gomodcache)], dryRun: false)
        #expect(report.failedItems.map(\.reason) == [.unsafeTarget])
        #expect(report.deletedItems.isEmpty)
        #expect(goCleanCalls(shell) == 0)
        #expect(FileManager.default.fileExists(atPath: gomodcache))
    }

    @Test("GOMODCACHE 等于主目录：扫描记问题不出条目，清理拒绝且不调用 go clean")
    func homeDirectoryIsRejected() async throws {
        let home = try makeHome()
        defer { home.remove() }
        // 主目录里即使恰好有 cache/download，也必须拒绝
        try FileManager.default.createDirectory(
            atPath: home.path("cache/download"), withIntermediateDirectories: true
        )
        try await expectRejected(gomodcache: home.path, home: home)
        #expect(FileManager.default.fileExists(atPath: home.path("notes.txt")))
    }

    @Test("GOMODCACHE 等于 ~/Documents：扫描记问题不出条目，清理拒绝且不调用 go clean")
    func firstLevelHomeDirectoryIsRejected() async throws {
        let home = try makeHome()
        defer { home.remove() }
        let documents = home.path("Documents")
        try FileManager.default.createDirectory(
            atPath: "\(documents)/cache/download", withIntermediateDirectories: true
        )
        try await expectRejected(gomodcache: documents, home: home)
        #expect(FileManager.default.fileExists(atPath: "\(documents)/thesis.txt"))
    }

    @Test("GOMODCACHE 缺少 cache/download：扫描记问题不出条目，清理拒绝且不调用 go clean")
    func missingDownloadCacheIsRejected() async throws {
        let home = try makeHome()
        defer { home.remove() }
        let custom = home.path("tools/modcache")
        try FileManager.default.createDirectory(atPath: "\(custom)/cache", withIntermediateDirectories: true)
        try Self.payload.write(to: URL(fileURLWithPath: "\(custom)/cache/blob"))
        try await expectRejected(gomodcache: custom, home: home)
    }

    @Test("正常 GOMODCACHE：扫描产出条目且无问题，清理调用 go clean 恰好一次")
    func regularModuleCacheIsAccepted() async throws {
        let home = try makeHome()
        defer { home.remove() }
        let custom = home.path("tools/modcache")
        try FileManager.default.createDirectory(
            atPath: "\(custom)/cache/download/example.com/a/@v", withIntermediateDirectories: true
        )
        try Self.payload.write(to: URL(fileURLWithPath: "\(custom)/cache/download/example.com/a/@v/v1.zip"))
        let shell = shell(gomodcache: custom)
        let module = DeveloperCachesModule(homeDirectory: home.url, homebrewCellarPaths: [], shell: shell)

        let result = try await module.scan(context: moduleScanContext(for: module))
        let items = goModuleItems(result)
        #expect(items.map(\.path) == [custom])
        #expect(result.issues.isEmpty, "\(result.issues)")

        let report = try await module.clean(items: items, dryRun: false)
        #expect(report.failedItems.isEmpty, "\(report.failedItems.map(\.error))")
        #expect(goCleanCalls(shell) == 1)
    }
}
