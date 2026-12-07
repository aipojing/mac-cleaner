import Foundation
import Testing
@testable import MacCleanerCore

/// 项目构建产物模块：发现、测量与条目内容（A1.1–A1.8、A1.14–A1.16、A1.21–A1.23）。
@Suite("Project artifacts module scan")
struct ProjectArtifactsModuleScanTests {
    private func scan(_ module: ProjectArtifactsModule) async throws -> ScanResult {
        try await module.scan(context: ScanContext())
    }

    @Test("A1.1 Cargo.toml + 20 MB target 产出一条 cargo 条目（默认阈值）")
    func cargoTargetDefaultThresholds() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeCargoProject("proj", targetBytes: 20 * 1024 * 1024)

        let module = ProjectArtifactsModule(
            homeDirectory: URL(fileURLWithPath: fx.root),
            rootOverrides: [fx.root]
        )
        let result = try await scan(module)
        #expect(result.module == .projectArtifacts)
        #expect(result.items.count == 1)
        let item = try #require(result.items.first)
        #expect(item.subcategory == "cargo")
        #expect(item.path == fx.path("proj/target"))
        #expect(item.size >= 20 * 1024 * 1024)
        #expect(Set(item.evidenceTags).isSuperset(of: ["build-artifact", "rebuildable", "cargo"]))
        #expect(item.displayName == "proj/target")
        #expect(item.fileIdentity?.kind == .directory)
    }

    @Test("默认阈值：产物 10 MB，incremental 1 GB")
    func defaultThresholds() {
        #expect(ProjectArtifactsModule.defaultMinimumArtifactSize == 10 * 1024 * 1024)
        #expect(ProjectArtifactsModule.defaultMinimumIncrementalSize == 1024 * 1024 * 1024)
    }

    @Test("A1.2 没有清单文件或 CACHEDIR.TAG 的 target 不产出条目")
    func targetWithoutEvidence() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.write("stuff/target/debug/x.bin", bytes: 256 * 1024)
        let result = try await scan(fx.module())
        #expect(result.items.isEmpty)
    }

    @Test("A1.4 嵌套 node_modules 只出一条；monorepo 子包各出一条")
    func nestedNodeModules() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeNodeProject("a")
        try fx.write("a/node_modules/b/package.json")
        try fx.write("a/node_modules/b/node_modules/c/index.js", bytes: 128 * 1024)
        try fx.write("mono/package.json")
        try fx.makeNodeProject("mono/packages/x")
        try fx.makeNodeProject("mono/packages/y")

        let paths = Set(try await scan(fx.module()).items.map(\.path))
        #expect(paths == [
            fx.path("a/node_modules"),
            fx.path("mono/packages/x/node_modules"),
            fx.path("mono/packages/y/node_modules"),
        ])
    }

    @Test("A1.5 发现阶段不读取命中目录内部：无读权限子目录不报错且不计入遍历")
    func discoveryDoesNotDescendIntoHits() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeCargoProject("proj")
        try fx.write("proj/target/locked/secret.bin")
        try fx.write("proj/target/a/b/c/d.bin")
        #expect(chmod(fx.path("proj/target/locked"), 0) == 0)

        let discovery = ProjectArtifactDiscovery(home: "/nonexistent-home")
        let result = try await discovery.discover(root: fx.root)
        #expect(result.matches.map(\.artifactPath) == [fx.path("proj/target")])
        // 根、proj、proj/Cargo.toml、proj/target：命中目录内部一个都不读
        #expect(result.visitedEntryCount == 4)

        let scanned = try await scan(fx.module())
        #expect(scanned.items.map(\.path) == [fx.path("proj/target")])
    }

    @Test("A1.6 Library、.Trash 与主目录第一层隐藏目录下的匹配不产出条目")
    func homeLevelSkips() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeNodeProject("Library/p")
        try fx.makeNodeProject(".Trash/p")
        try fx.makeNodeProject(".hidden/p")
        try fx.makeNodeProject("code/p")
        try fx.write("code/q/.venv/pyvenv.cfg")
        try fx.write("code/q/.venv/lib/site.bin", bytes: 128 * 1024)

        let paths = Set(try await scan(fx.module()).items.map(\.path))
        #expect(paths == [fx.path("code/p/node_modules"), fx.path("code/q/.venv")])
    }

    @Test("A1.7 小于阈值的命中不产出条目")
    func belowThreshold() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeNodeProject("small", bytes: 4 * 1024)
        try fx.makeNodeProject("big", bytes: 256 * 1024)
        let paths = try await scan(fx.module()).items.map(\.path)
        #expect(paths == [fx.path("big/node_modules")])
    }

    struct StaleCase: Sendable, CustomTestStringConvertible {
        let days: Double
        let tags: Set<String>
        var testDescription: String { "\(Int(days)) 天前" }
    }

    @Test("A1.8 陈旧标签与 lastActivityDate", arguments: [
        StaleCase(days: 3, tags: []),
        StaleCase(days: 10, tags: ["stale-7d"]),
        StaleCase(days: 45, tags: ["stale-7d", "stale-30d"]),
        StaleCase(days: 100, tags: ["stale-7d", "stale-30d", "stale-90d"]),
    ])
    func staleTags(_ testCase: StaleCase) async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        // 整秒时间，保证文件系统写回的修改时间与期望值逐位相等
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let manifestDate = now.addingTimeInterval(-testCase.days * 86_400)
        try fx.makeNodeProject("p")
        // 产物目录修改时间不晚于清单文件（活动时间取三者最大值）
        try fx.setActivity(project: "p", manifest: "package.json", artifact: "node_modules", date: manifestDate)

        let item = try #require(try await scan(fx.module(now: now)).items.first)
        let staleTags = Set(item.evidenceTags.filter { $0.hasPrefix("stale-") })
        #expect(staleTags == testCase.tags)
        #expect(item.lastActivityDate == manifestDate)
        if testCase.days > 7 {
            #expect(item.displayName == "p/node_modules（\(Int(testCase.days)) 天未活动）")
        } else {
            #expect(item.displayName == "p/node_modules")
        }
    }

    @Test("活动时间取清单、产物目录与 .git/index 的最大值")
    func activityUsesGitIndex() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        let old = Date(timeIntervalSince1970: 1_600_000_000)
        let recent = Date(timeIntervalSince1970: 1_700_000_000)
        try fx.makeNodeProject("p")
        try fx.write("p/.git/index")
        try fx.setActivity(project: "p", manifest: "package.json", artifact: "node_modules", date: old)
        try fx.setModificationDate("p/.git/index", recent)

        let item = try #require(try await scan(fx.module()).items.first)
        #expect(item.lastActivityDate == recent)
    }

    @Test("A1.14 incremental 达到阈值时父子两条并存，子条目带标签")
    func incrementalSubItem() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeCargoProject("proj")
        try fx.write("proj/target/debug/incremental/a.bin", bytes: 1024 * 1024)

        let items = try await scan(fx.module()).items
        #expect(Set(items.map(\.path)) == [fx.path("proj/target"), fx.path("proj/target/debug/incremental")])
        let child = try #require(items.first { $0.path.hasSuffix("incremental") })
        let parent = try #require(items.first { $0.path.hasSuffix("target") })
        #expect(Set(child.evidenceTags).isSuperset(of: ["cargo-incremental", "sub-artifact", "cargo", "build-artifact"]))
        #expect(!parent.evidenceTags.contains("sub-artifact"))
        #expect(child.displayName == "proj/target/debug/incremental")
        #expect(child.lastActivityDate == parent.lastActivityDate)
        #expect(child.subcategory == "cargo")
    }

    @Test("A1.14 incremental 低于阈值时只产出 target")
    func incrementalBelowThreshold() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeCargoProject("proj")
        try fx.write("proj/target/debug/incremental/a.bin", bytes: 200 * 1024)
        let items = try await scan(fx.module()).items
        #expect(items.map(\.path) == [fx.path("proj/target")])
    }

    @Test("A1.15 三元组目录下的 incremental 产出子条目；build/x/incremental 不产出")
    func incrementalTripleShape() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeCargoProject("proj")
        try fx.write("proj/target/aarch64-apple-darwin/release/incremental/a.bin", bytes: 1024 * 1024)
        try fx.write("proj/target/debug/build/x/incremental/a.bin", bytes: 1024 * 1024)

        let items = try await scan(fx.module()).items
        #expect(Set(items.map(\.path)) == [
            fx.path("proj/target"),
            fx.path("proj/target/aarch64-apple-darwin/release/incremental"),
        ])
        let child = try #require(items.first { $0.path.hasSuffix("incremental") })
        #expect(child.displayName == "proj/target/aarch64-apple-darwin/release/incremental")
    }

    @Test("A1.16 父子共存时模块 totalSize 等于 target 大小")
    func totalSizeIsParentSize() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeCargoProject("proj")
        try fx.write("proj/target/debug/incremental/a.bin", bytes: 1024 * 1024)

        let result = try await scan(fx.module())
        let parent = try #require(result.items.first { $0.path.hasSuffix("target") })
        #expect(result.items.count == 2)
        #expect(result.totalSize == parent.allocatedSize)
    }

    @Test("A1.21 配置 [A, A/sub, B] 时只遍历 A 与 B，A/sub 下的命中只出现一次")
    func configuredRootsCollapse() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeNodeProject("A/sub/p")
        try fx.makeNodeProject("B/q")
        try fx.makeNodeProject("C/r")
        let module = fx.module(roots: [fx.path("A"), fx.path("A/sub"), fx.path("B")])
        #expect(module.effectiveRoots().roots == [fx.path("A"), fx.path("B")])

        let paths = try await scan(module).items.map(\.path).sorted()
        #expect(paths == [fx.path("A/sub/p/node_modules"), fx.path("B/q/node_modules")])
    }

    @Test("A1.21 未配置时扫描根为主目录（配置文件位于主目录下）")
    func storeDefaultsToHome() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeNodeProject("code/p")
        let module = ProjectArtifactsModule(
            homeDirectory: URL(fileURLWithPath: fx.root),
            minimumArtifactSize: ProjectArtifactsFixture.smallArtifactThreshold
        )
        #expect(module.effectiveRoots().roots == [fx.root])
        #expect(try await scan(module).items.map(\.path) == [fx.path("code/p/node_modules")])
    }

    @Test("A1.22 配置中的非法根被丢弃并写入 issues，其余合法根照常扫描")
    func invalidConfiguredRoots() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeNodeProject("B/q")
        try fx.mkdir("Library/x")
        let invalid = ["/", fx.path("Library/x"), fx.path("missing"), "relative/dir"]
        try ProjectRootStore(home: fx.root).save(invalid + [fx.path("B")])

        let module = ProjectArtifactsModule(
            homeDirectory: URL(fileURLWithPath: fx.root),
            minimumArtifactSize: ProjectArtifactsFixture.smallArtifactThreshold
        )
        let result = try await scan(module)
        #expect(result.items.map(\.path) == [fx.path("B/q/node_modules")])
        #expect(result.issues.count == 4)
        #expect(Set(result.issues.map(\.path)) == Set(invalid))
    }

    @Test("A1.23 覆盖根只返回该目录下的命中且不写配置")
    func overrideRootsOnly() async throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeNodeProject("A/p")
        try fx.makeNodeProject("B/q")
        let module = fx.module(roots: [fx.path("B")])
        #expect(try await scan(module).items.map(\.path) == [fx.path("B/q/node_modules")])
        #expect(!FileManager.default.fileExists(atPath: ProjectRootStore(home: fx.root).storePath))
    }
}
