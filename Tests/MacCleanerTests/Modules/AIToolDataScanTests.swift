import Foundation
import Testing
@testable import MacCleanerCore

/// M6 AI 工具数据的条目化扫描（A6.1、A6.2、A6.3、A6.6 的模型层部分）。
@Suite("AI 工具数据扫描")
struct AIToolDataScanTests {
    private typealias Fixture = AIToolDataFixture

    @Test("A6.1 三个工作树产出三条；有未提交改动的带 uncommitted-changes 且不具备批量资格")
    func worktreesProduceOneItemEach() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        try Fixture.worktrees(home)
        let shell = Fixture.stubbedGitShell(home)

        let result = try await Fixture.scan(Fixture.module(home, shell: shell))
        let worktrees = result.items.filter { $0.evidenceTags.contains(AIToolDataTags.codexWorktree) }
        let byPath = Dictionary(uniqueKeysWithValues: worktrees.map { ($0.path, $0) })

        #expect(Set(byPath.keys) == [
            home.path(".codex/worktrees/clean-task"),
            home.path(".codex/worktrees/dirty-task"),
            home.path(".codex/worktrees/plain-task"),
        ])
        let dirty = try #require(byPath[home.path(".codex/worktrees/dirty-task")])
        #expect(dirty.evidenceTags.contains(AIToolDataTags.uncommittedChanges))
        #expect(!CleanupSelectionPolicy.isBulkEligible(dirty))
        #expect(dirty.displayName.contains("未提交"))
        let clean = try #require(byPath[home.path(".codex/worktrees/clean-task")])
        #expect(!clean.evidenceTags.contains(AIToolDataTags.uncommittedChanges))
        #expect(CleanupSelectionPolicy.isBulkEligible(clean))
        #expect(CleanupSelectionPolicy.isBulkEligible(try #require(byPath[home.path(".codex/worktrees/plain-task")])))
        #expect(result.issues.isEmpty)
        #expect(shell.unmatchedCommands.isEmpty)
    }

    @Test("git status 无法执行时工作树带 git-status-unknown，不具备批量资格，并记一条 issue")
    func unknownStatusIsConservative() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        try Fixture.worktrees(home)

        let result = try await Fixture.scan(Fixture.module(home, shell: UnavailableShellExecutor()))
        let clean = try #require(result.items.first { $0.path == home.path(".codex/worktrees/clean-task") })

        #expect(clean.evidenceTags.contains(AIToolDataTags.gitStatusUnknown))
        #expect(!CleanupSelectionPolicy.isBulkEligible(clean))
        #expect(result.issues.contains { $0.path == home.path(Fixture.cleanCheckout) })
    }

    @Test("git status 超时记为 timed-out issue，条目按状态未知处理")
    func stuckGitStatusTimesOut() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        try Fixture.worktrees(home)
        let shell = StallingShellExecutor(
            base: Fixture.stubbedGitShell(home),
            stalled: [Fixture.statusCommand(home, Fixture.cleanCheckout)]
        )
        let module = AIToolCachesModule(
            homeDirectory: home.url,
            shell: shell,
            deletionExecutor: FixtureTrash(root: home.path("FixtureTrash")).executor,
            gitStatusTimeout: .milliseconds(200)
        )

        let result = try await Fixture.scan(module)

        let issue = try #require(result.issues.first { $0.path == home.path(Fixture.cleanCheckout) })
        #expect(issue.reason == .timedOut)
        let clean = try #require(result.items.first { $0.path == home.path(".codex/worktrees/clean-task") })
        #expect(clean.evidenceTags.contains(AIToolDataTags.gitStatusUnknown))
    }

    @Test("只有 .codex-worktree-name 的空壳目录不产出条目")
    func emptyWorktreeShellIsSkipped() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        try Fixture.worktrees(home)

        let result = try await Fixture.scan(Fixture.module(home, shell: Fixture.stubbedGitShell(home)))

        #expect(!result.items.contains { $0.path == home.path(".codex/worktrees/shell-only") })
    }

    @Test("A6.2 ops 三个目录产出三条 user-work 条目（显示名带修改日期）；sessions 每月一条 session-history")
    func opsAndSessionsAreItemized() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        try Fixture.opsAndSessions(home)
        let modified = Date(timeIntervalSince1970: 1_793_000_000) // 2026-10-26（UTC）
        try FileManager.default.setAttributes(
            [.modificationDate: modified],
            ofItemAtPath: home.path(".codex/ops/handoff-a")
        )

        let result = try await Fixture.scan(Fixture.module(home))
        let ops = result.items.filter { $0.evidenceTags.contains(AIToolDataTags.userWork) }
        let sessions = result.items.filter { $0.evidenceTags.contains(AIToolDataTags.sessionHistory) }

        #expect(Set(ops.map(\.path)) == Set(["handoff-a", "evidence-b", "loadtest-c"].map { home.path(".codex/ops/\($0)") }))
        let handoff = try #require(ops.first { $0.path.hasSuffix("handoff-a") })
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        #expect(handoff.displayName.contains(formatter.string(from: modified)))
        #expect(Set(sessions.map(\.path)) == [
            home.path(".codex/sessions/2026/10"),
            home.path(".codex/sessions/2026/11"),
        ])
        #expect(sessions.contains { $0.displayName.contains("2026-10") })
    }

    @Test("A6.6 工作产出与会话记录都不具备批量资格")
    func opsAndSessionsAreNotBulkEligible() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        try Fixture.opsAndSessions(home)
        try Fixture.claudeProjects(home)
        try Fixture.write(home, ".codex/archived_sessions/rollout-x.jsonl", "{}")

        let result = try await Fixture.scan(Fixture.module(home))
        let restricted = result.items.filter {
            $0.evidenceTags.contains(AIToolDataTags.userWork) || $0.evidenceTags.contains(AIToolDataTags.sessionHistory)
        }

        let expectedCount = 8 // ops 3 + sessions 2 + claude 2 + archived 1
        #expect(restricted.count == expectedCount)
        #expect(restricted.allSatisfy { !CleanupSelectionPolicy.isBulkEligible($0) })
        #expect(restricted.allSatisfy { CleanupSelectionPolicy.isSelectable($0) })
    }

    @Test("A6.3 清单里不再有 ~/.claude/.cache；~/.claude/projects 每个项目一条")
    func claudeProjectsAreItemized() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        try Fixture.claudeProjects(home)

        let module = Fixture.module(home)
        let result = try await Fixture.scan(module)

        #expect(!result.items.contains { $0.path == home.path(".claude/.cache") })
        #expect(!AIToolCachesModule.homeRoots(home: home.path).contains(home.path(".claude/.cache")))
        #expect(!module.directorySizeRoots.contains(home.path(".claude/.cache")))
        let projects = result.items.filter { $0.path.hasPrefix(home.path(".claude/projects/")) }
        #expect(Set(projects.map(\.path)) == [
            home.path(".claude/projects/-Users-x-alpha"),
            home.path(".claude/projects/-Users-x-beta"),
        ])
        #expect(projects.allSatisfy { $0.subcategory == "claude" })
        #expect(!result.items.contains { $0.path == home.path(".claude") })
    }

    @Test("HuggingFace hub 下每个 models--* 一条，显示 org/name，具备批量资格")
    func huggingFaceModelsAreItemized() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        try Fixture.huggingFaceModel(home, name: "org--alpha")
        try Fixture.huggingFaceModel(home, name: "org--beta")
        try Fixture.write(home, ".cache/huggingface/hub/datasets--org--data/blobs/x", "data")

        let result = try await Fixture.scan(Fixture.module(home))
        let models = result.items.filter { $0.subcategory == "huggingface" }

        #expect(Set(models.map(\.path)) == [
            home.path(".cache/huggingface/hub/models--org--alpha"),
            home.path(".cache/huggingface/hub/models--org--beta"),
        ])
        #expect(models.contains { $0.displayName.contains("org/alpha") })
        #expect(models.allSatisfy { CleanupSelectionPolicy.isBulkEligible($0) })
    }

    @Test("codex-runtimes 与 archived_sessions 各产出一条")
    func codexRuntimesAndArchivedSessions() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        try Fixture.write(home, ".cache/codex-runtimes/node/bin", "runtime")
        try Fixture.write(home, ".codex/archived_sessions/rollout-x.jsonl", "{}")

        let result = try await Fixture.scan(Fixture.module(home))

        let runtimes = try #require(result.items.first { $0.path == home.path(".cache/codex-runtimes") })
        #expect(CleanupSelectionPolicy.isBulkEligible(runtimes))
        let archived = try #require(result.items.first { $0.path == home.path(".codex/archived_sessions") })
        #expect(archived.evidenceTags.contains(AIToolDataTags.sessionHistory))
    }

    @Test("新增数据目录都声明为共享快照根，尺寸来自快照")
    func dataContainersAreSnapshotRoots() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let module = Fixture.module(home)

        for relative in [
            ".codex/worktrees", ".codex/ops", ".codex/sessions", ".codex/archived_sessions",
            ".claude/projects", ".cache/huggingface/hub", ".cache/codex-runtimes",
        ] {
            #expect(module.directorySizeRoots.contains(home.path(relative)), "\(relative) 不是快照根")
        }
    }

    @Test("数据目录无读权限时记一条 permission-denied issue，其他条目照常")
    func unreadableContainerIsReported() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        try Fixture.opsAndSessions(home)
        try Fixture.claudeProjects(home)
        let ops = home.path(".codex/ops")
        chmod(ops, 0o000)
        defer { chmod(ops, 0o755) }

        let result = try await Fixture.scan(Fixture.module(home))

        #expect(result.issues.contains { $0.path == ops && $0.reason == .permissionDenied })
        #expect(result.items.contains { $0.path.hasPrefix(home.path(".claude/projects/")) })
    }

    @Test("isAvailable：只有 ~/.codex/ops 时模块可用")
    func availableWithOnlyCodexOps() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        try Fixture.write(home, ".codex/ops/a/report.md", "x")

        #expect(Fixture.module(home).isAvailable())
    }

    @Test("每个 dataPaths 条目带 tool-data 且不具备批量资格")
    func dataPathItemsAreNotBulkEligible() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let paths = Set(AIToolCachesModule.dataPaths(home: home.path))
        #expect(!paths.isEmpty)
        for path in paths {
            let file = (path as NSString).appendingPathComponent("payload.bin")
            try FileManager.default.createDirectory(
                atPath: (file as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true
            )
            try Data("data".utf8).write(to: URL(fileURLWithPath: file))
        }
        try Fixture.write(home, ".codex/cache/payload.bin", "cache")

        let result = try await Fixture.scan(Fixture.module(home))
        let dataItems = result.items.filter { paths.contains($0.path) }

        #expect(Set(dataItems.map(\.path)) == paths)
        #expect(dataItems.allSatisfy { $0.evidenceTags.contains(AIToolDataTags.toolData) })
        #expect(dataItems.allSatisfy { $0.displayName.contains("含数据") })
        #expect(dataItems.allSatisfy { !CleanupSelectionPolicy.isBulkEligible($0) })
        let cache = try #require(result.items.first { $0.path == home.path(".codex/cache") })
        #expect(!cache.evidenceTags.contains(AIToolDataTags.toolData))
        #expect(CleanupSelectionPolicy.isBulkEligible(cache))
    }
}
