import Foundation
import Testing
@testable import MacCleanerCore

/// 项目构建产物模块清理（A1.9、A1.10、A1.17、A1.18、A1.24）。
/// 所有删除只发生在临时夹具内。
@Suite("Project artifacts module clean")
struct ProjectArtifactsModuleCleanTests {
    private func scan(_ module: ProjectArtifactsModule) async throws -> [CleanableItem] {
        try await module.scan(context: ScanContext()).items
    }

    @Test("清理为永久删除，不进废纸篓")
    func permanentDeletion() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeNodeProject("p")
        let module = fx.module()
        let items = try await scan(module)

        let report = try await module.clean(items: items, dryRun: false)
        #expect(report.successCount == 1)
        #expect(report.deletedItems.allSatisfy { !$0.movedToTrash })
        #expect(!fx.exists("p/node_modules"))
        #expect(fx.exists("p/package.json"))
    }

    @Test("A1.9 清理前清单文件消失：unsafeTarget 失败，目录仍在")
    func manifestRemovedBeforeClean() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeCargoProject("proj")
        let module = fx.module()
        let items = try await scan(module)
        try FileManager.default.removeItem(atPath: fx.path("proj/Cargo.toml"))

        let report = try await module.clean(items: items, dryRun: false)
        #expect(report.successCount == 0)
        #expect(report.failedItems.map(\.reason) == [.unsafeTarget])
        #expect(fx.exists("proj/target"))
    }

    @Test("A1.9 dry-run 同样执行重新匹配")
    func manifestRemovedBeforeDryRun() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeNodeProject("p")
        let module = fx.module()
        let items = try await scan(module)
        try FileManager.default.removeItem(atPath: fx.path("p/package.json"))

        let report = try await module.clean(items: items, dryRun: true)
        #expect(report.failedItems.map(\.reason) == [.unsafeTarget])
    }

    @Test("A1.10 产物目录被同名新目录替换：identityChanged")
    func artifactReplaced() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeNodeProject("p")
        let module = fx.module()
        let items = try await scan(module)
        try FileManager.default.removeItem(atPath: fx.path("p/node_modules"))
        try fx.write("p/node_modules/other/index.js")

        let report = try await module.clean(items: items, dryRun: false)
        #expect(report.failedItems.map(\.reason) == [.identityChanged])
        #expect(fx.exists("p/node_modules/other/index.js"))
    }

    @Test("A1.17 同时选中父子：只删父目录一次，成功数为 1，无失败")
    func parentAndChildSelected() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeCargoProject("proj")
        try fx.write("proj/target/debug/incremental/a.bin", bytes: 1024 * 1024)
        let module = fx.module()
        let items = try await scan(module)
        #expect(items.count == 2)

        let report = try await module.clean(items: items, dryRun: false)
        #expect(report.successCount == 1)
        #expect(report.failureCount == 0)
        #expect(report.deletedItems.map(\.path) == [fx.path("proj/target")])
        #expect(!fx.exists("proj/target"))
    }

    @Test("A1.18 只选子条目：incremental 删除，deps 保留")
    func childOnlySelected() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeCargoProject("proj")
        try fx.write("proj/target/debug/incremental/a.bin", bytes: 1024 * 1024)
        let module = fx.module()
        let child = try #require(try await scan(module).first { $0.path.hasSuffix("incremental") })

        let report = try await module.clean(items: [child], dryRun: false)
        #expect(report.successCount == 1)
        #expect(!fx.exists("proj/target/debug/incremental"))
        #expect(fx.exists("proj/target/debug/deps"))
    }

    @Test("incremental 子条目在所属 target 证据消失时拒绝删除")
    func childRematchRequiresCargoTarget() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeCargoProject("proj")
        try fx.write("proj/target/debug/incremental/a.bin", bytes: 1024 * 1024)
        let module = fx.module()
        let child = try #require(try await scan(module).first { $0.path.hasSuffix("incremental") })
        try FileManager.default.removeItem(atPath: fx.path("proj/Cargo.toml"))

        let report = try await module.clean(items: [child], dryRun: false)
        #expect(report.failedItems.map(\.reason) == [.unsafeTarget])
        #expect(fx.exists("proj/target/debug/incremental"))
    }

    @Test("A1.24 扫描根为 B 时，B 之外的匹配目录被 DeletionGuard 以 unsafeTarget 拒绝")
    func outsideScanRootRejected() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeNodeProject("A/p")
        try fx.mkdir("B")
        let items = try await scan(fx.module(roots: [fx.path("A")]))
        #expect(items.count == 1)

        let report = try await fx.module(roots: [fx.path("B")]).clean(items: items, dryRun: false)
        #expect(report.failedItems.map(\.reason) == [.unsafeTarget])
        #expect(fx.exists("A/p/node_modules"))
    }

    @Test("删除策略：允许根等于生效扫描根")
    func policyRootsFollowScanRoots() {
        let catalog = DeletionPolicyCatalog(home: "/Users/x", projectRoots: ["/Volumes/Work"])
        #expect(catalog.policy(for: .projectArtifacts).allowedRoots == ["/Volumes/Work"])
        #expect(DeletionPolicyCatalog(home: "/Users/x").policy(for: .projectArtifacts).allowedRoots == ["/Users/x"])
    }
}
