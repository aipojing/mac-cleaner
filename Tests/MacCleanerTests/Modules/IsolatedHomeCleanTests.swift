import Foundation
import Testing
@testable import MacCleanerCore

/// 以替代主目录构造的模块（`MAC_CLEANER_HOME` 隔离运行）必须按该主目录
/// 生成删除策略，才能清理夹具里的条目；用真实主目录的策略会以
/// `outsideAllowedRoots` 失败。
@Suite("隔离主目录下的清理")
struct IsolatedHomeCleanTests {
    private func scanAndClean(
        _ module: any CleanerModule,
        path: String
    ) async throws -> CleanupReport {
        let result = try await module.scan(context: moduleScanContext(for: module))
        let items = result.items.filter { $0.path == path }
        #expect(items.count == 1, "扫描结果里没有 \(path)")
        return try await module.clean(items: items, dryRun: false)
    }

    @Test("Xcode：隔离主目录下能删除 DerivedData 夹具条目")
    func xcodeCleansFixture() async throws {
        let home = try TemporaryHome.fixture(files: [
            "Library/Developer/Xcode/DerivedData/App-abc/payload.bin": "derived",
        ])
        defer { home.remove() }
        let path = home.path("Library/Developer/Xcode/DerivedData/App-abc")

        let report = try await scanAndClean(XcodeModule(homeDirectory: home.url), path: path)

        #expect(report.failedItems.map(\.error) == [])
        #expect(report.successCount == 1)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test("Android SDK：隔离主目录下能删除 .android/cache 夹具条目")
    func androidCleansFixture() async throws {
        let home = try TemporaryHome.fixture(files: [
            ".android/cache/payload.bin": "android",
        ])
        defer { home.remove() }
        let path = home.path(".android/cache")

        let module = AndroidSDKModule(homeDirectory: home.url, environment: [:])
        let report = try await scanAndClean(module, path: path)

        #expect(report.failedItems.map(\.error) == [])
        #expect(report.successCount == 1)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test("Android SDK：注入的 ANDROID_HOME 下的条目同样在允许范围内")
    func androidEnvironmentRootIsAllowed() async throws {
        let home = try TemporaryHome.fixture(files: [
            "custom-sdk/platforms/android-30/a.bin": "old",
            "custom-sdk/platforms/android-34/b.bin": "new",
        ])
        defer { home.remove() }
        let sdk = home.path("custom-sdk")
        let module = AndroidSDKModule(homeDirectory: home.url, environment: ["ANDROID_HOME": sdk])
        let result = try await module.scan(context: moduleScanContext(for: module))
        let items = result.items.filter { $0.path.hasPrefix(sdk + "/platforms/") }
        try #require(!items.isEmpty)

        let report = try await module.clean(items: items, dryRun: true)

        #expect(report.failedItems.map(\.error) == [])
    }

    @Test("系统日志：隔离主目录下能删除用户日志夹具条目")
    func systemLogsCleansFixture() async throws {
        let home = try TemporaryHome.fixture(files: [
            "Library/Logs/FixtureApp/big.log": String(repeating: "x", count: 1_300_000),
        ])
        defer { home.remove() }
        let path = home.path("Library/Logs/FixtureApp")
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-40 * 24 * 60 * 60)],
            ofItemAtPath: path
        )

        let report = try await scanAndClean(SystemLogsModule(homeDirectory: home.url), path: path)

        #expect(report.failedItems.map(\.error) == [])
        #expect(report.successCount == 1)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test("Docker：隔离主目录下能删除 buildx 夹具条目")
    func dockerCleansFixture() async throws {
        let home = try TemporaryHome.fixture(files: [
            ".docker/buildx/refs/payload.bin": "buildx",
        ])
        defer { home.remove() }
        let path = home.path(".docker/buildx")

        let report = try await scanAndClean(DockerModule(homeDirectory: home.url), path: path)

        #expect(report.failedItems.map(\.error) == [])
        #expect(report.successCount == 1)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test("AI 工具缓存：隔离主目录下能把缓存夹具条目移入废纸篓")
    func aiToolCachesCleansFixture() async throws {
        let home = try TemporaryHome.fixture(files: [
            ".codex/cache/payload.bin": "codex",
        ])
        defer { home.remove() }
        let path = home.path(".codex/cache")
        let trash = FixtureTrash(root: home.path("FixtureTrash"))

        let module = AIToolCachesModule(homeDirectory: home.url, deletionExecutor: trash.executor)
        let report = try await scanAndClean(module, path: path)

        #expect(report.failedItems.map(\.error) == [])
        #expect(report.successCount == 1)
        #expect(report.trashedSize > 0)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test("应用缓存：隔离主目录下的删除策略按该主目录生成")
    func applicationCachesUsesIsolatedPolicy() async throws {
        let home = try TemporaryHome.fixture(files: [
            "Library/Caches/com.example.isolated/payload.bin": "cache",
        ])
        defer { home.remove() }
        let path = home.path("Library/Caches/com.example.isolated")
        let identity = try POSIXFileIdentityProvider().identity(at: path)
        let item = CleanableItem(
            path: path,
            displayName: "fixture",
            size: 5,
            category: .applicationCaches,
            fileIdentity: identity
        )

        let module = ApplicationCachesModule(homeDirectory: home.url)
        let report = try await module.clean(items: [item], dryRun: true)

        #expect(report.failedItems.map(\.error) == [])
        #expect(report.successCount == 1)
    }
}

/// 测试用“废纸篓”：把条目移到夹具内的目录，不触碰真实的 ~/.Trash。
struct FixtureTrash: Sendable {
    let root: String

    var executor: SecureDeletionExecutor {
        let root = root
        return SecureDeletionExecutor(trashItem: { url in
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
            let destination = URL(fileURLWithPath: root)
                .appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: destination)
        })
    }
}
