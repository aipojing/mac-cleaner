import Foundation
import Testing
@testable import MacCleanerCore

/// M6 AI 工具数据的清理（A6.3、A6.4、A6.5、A6.7 与 Codex 工作树）。
/// 废纸篓由 `FixtureTrash` 代替，不触碰真实的 ~/.Trash。
@Suite("AI 工具数据清理")
struct AIToolDataCleanTests {
    private typealias Fixture = AIToolDataFixture

    private func commandLines(_ shell: MockShellExecutor) -> [String] {
        shell.executedCommands.map { ([$0.command] + $0.arguments).joined(separator: " ") }
    }

    @Test("A6.7 清理工作产出与会话记录走废纸篓：计入移入废纸篓大小，不计入实际释放")
    func opsAndSessionsGoToTrash() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        try Fixture.opsAndSessions(home)
        let module = Fixture.module(home)
        let items = try await Fixture.scan(module).items.filter {
            $0.evidenceTags.contains(AIToolDataTags.userWork) || $0.evidenceTags.contains(AIToolDataTags.sessionHistory)
        }
        try #require(items.count == 5)

        let report = try await module.clean(items: items, dryRun: false)

        #expect(report.failedItems.map(\.error) == [])
        #expect(report.deletedItems.allSatisfy { $0.movedToTrash })
        #expect(report.trashedSize == items.reduce(0) { $0 + $1.size })
        #expect(report.actualFreed == 0)
        #expect(items.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        #expect(FileManager.default.fileExists(atPath: home.path(".codex/ops")))
        #expect(FileManager.default.fileExists(atPath: home.path(".codex/sessions/2026")))
    }

    @Test("A6.3 Claude 项目会话清理方式为废纸篓")
    func claudeProjectGoesToTrash() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        try Fixture.claudeProjects(home)
        let module = Fixture.module(home)
        let item = try #require(try await Fixture.scan(module).items.first {
            $0.path == home.path(".claude/projects/-Users-x-alpha")
        })

        let report = try await module.clean(items: [item], dryRun: false)

        #expect(report.deletedItems.map(\.movedToTrash) == [true])
        #expect(!FileManager.default.fileExists(atPath: item.path))
        #expect(FileManager.default.fileExists(atPath: home.path(".claude/projects/-Users-x-beta")))
        #expect(FileManager.default.fileExists(atPath: home.path(".claude/settings.json")))
    }

    @Test("A6.4 删除 models--org--name 后整个目录不存在，hub 下没有失效的符号链接")
    func huggingFaceModelIsRemovedWhole() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        try Fixture.huggingFaceModel(home, name: "org--alpha")
        try Fixture.huggingFaceModel(home, name: "org--beta")
        let module = Fixture.module(home)
        let target = home.path(".cache/huggingface/hub/models--org--alpha")
        let item = try #require(try await Fixture.scan(module).items.first { $0.path == target })

        let report = try await module.clean(items: [item], dryRun: false)

        #expect(report.failedItems.map(\.error) == [])
        #expect(!FileManager.default.fileExists(atPath: target))
        #expect(Self.danglingSymlinks(under: home.path(".cache/huggingface/hub")).isEmpty)
        #expect(FileManager.default.fileExists(atPath: home.path(".cache/huggingface/hub/models--org--beta/blobs/abc123")))
    }

    @Test("A6.5 ~/.claude、~/.claude/settings.json、~/.codex/config.toml 均被 DeletionGuard 拒绝")
    func configurationPathsAreRejected() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        try Fixture.claudeProjects(home)
        try Fixture.write(home, ".codex/config.toml", "model = 'x'")
        let provider = POSIXFileIdentityProvider()
        let targets = [".claude", ".claude/settings.json", ".codex/config.toml"].map(home.path)
        let items = try targets.map { path in
            CleanableItem(
                path: path, displayName: path, size: 1, category: .aiToolCaches,
                fileIdentity: try provider.identity(at: path)
            )
        }
        let policy = DeletionPolicyCatalog(home: home.path).policy(for: .aiToolCaches)
        let guardrail = DeletionGuard(
            allowedRoots: policy.allowedRoots,
            identityProvider: provider,
            protectedExactPaths: policy.protectedExactPaths,
            protectedSubtrees: policy.protectedSubtrees
        )

        for item in items {
            #expect(throws: DeletionGuardError.self) {
                _ = try guardrail.validate(path: item.path, expectedIdentity: item.fileIdentity)
            }
        }
        let report = try await Fixture.module(home).clean(items: items, dryRun: false)
        #expect(report.failedItems.count == 3)
        #expect(report.failedItems.allSatisfy { $0.reason == .unsafeTarget })
        #expect(targets.allSatisfy { FileManager.default.fileExists(atPath: $0) })
    }

    @Test("数据目录本身、会话年份目录与 hub 内的非模型目录被拒绝")
    func containersAndForeignShapesAreRejected() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        try Fixture.opsAndSessions(home)
        try Fixture.huggingFaceModel(home, name: "org--alpha")
        try Fixture.write(home, ".cache/huggingface/hub/datasets--org--data/blobs/x", "data")
        let provider = POSIXFileIdentityProvider()
        let targets = [
            ".codex/ops", ".codex/sessions", ".codex/sessions/2026",
            ".cache/huggingface/hub", ".cache/huggingface/hub/datasets--org--data",
            ".cache/huggingface/hub/models--org--alpha/blobs",
        ].map(home.path)
        let items = try targets.map { path in
            CleanableItem(
                path: path, displayName: path, size: 1, category: .aiToolCaches,
                fileIdentity: try provider.identity(at: path)
            )
        }

        let report = try await Fixture.module(home).clean(items: items, dryRun: false)

        #expect(report.successCount == 0)
        #expect(report.failedItems.count == targets.count)
        #expect(report.failedItems.allSatisfy { $0.reason == .unsafeTarget })
        #expect(targets.allSatisfy { FileManager.default.fileExists(atPath: $0) })
    }

    @Test("工作树清理先对其中的检出执行 git worktree remove，再把目录移入废纸篓")
    func worktreeCleanRemovesCheckoutViaGit() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        try Fixture.worktrees(home)
        let module = Fixture.module(home, shell: Fixture.stubbedGitShell(home))
        let item = try #require(try await Fixture.scan(module).items.first {
            $0.path == home.path(".codex/worktrees/clean-task")
        })
        let shell = MockShellExecutor()
        let status = Fixture.statusCommand(home, Fixture.cleanCheckout)
        let remove = "git --git-dir \(home.path("main/.git")) worktree remove \(home.path(Fixture.cleanCheckout))"
        shell.setResponse(for: status, stdout: "")
        shell.setResponse(for: remove, stdout: "")

        let report = try await Fixture.module(home, shell: shell).clean(items: [item], dryRun: false)

        #expect(commandLines(shell) == [status, remove])
        #expect(report.failedItems.map(\.error) == [])
        #expect(report.successCount == 1)
        #expect(!FileManager.default.fileExists(atPath: item.path))
    }

    @Test("git worktree remove 失败（例如有未提交改动）时整个目录移入废纸篓，并在报告里说明")
    func worktreeFallsBackToTrashWhenGitRefuses() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        try Fixture.worktrees(home)
        let module = Fixture.module(home, shell: Fixture.stubbedGitShell(home))
        let item = try #require(try await Fixture.scan(module).items.first {
            $0.path == home.path(".codex/worktrees/dirty-task")
        })
        let shell = MockShellExecutor()
        let remove = "git --git-dir \(home.path("main/.git")) worktree remove \(home.path(Fixture.dirtyCheckout))"
        shell.setResponse(for: remove, stderr: "fatal: contains modified or untracked files", exitCode: 128)

        let report = try await Fixture.module(home, shell: shell).clean(items: [item], dryRun: false)

        #expect(report.successCount == 1)
        #expect(report.deletedItems.first?.movedToTrash == true)
        #expect(report.notes.contains { $0.contains("git worktree prune") })
        #expect(!FileManager.default.fileExists(atPath: item.path))
    }

    @Test("主仓库无法定位时直接把工作树目录移入废纸篓，不调用 git")
    func worktreeWithoutMainRepositoryIsTrashed() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        try Fixture.worktrees(home)
        try FileManager.default.removeItem(atPath: home.path("main"))
        let module = Fixture.module(home, shell: Fixture.stubbedGitShell(home))
        let item = try #require(try await Fixture.scan(module).items.first {
            $0.path == home.path(".codex/worktrees/clean-task")
        })
        let shell = MockShellExecutor()

        let report = try await Fixture.module(home, shell: shell).clean(items: [item], dryRun: false)

        #expect(shell.executedCommands.isEmpty)
        #expect(report.successCount == 1)
        #expect(!FileManager.default.fileExists(atPath: item.path))
    }

    @Test("试运行不调用 git，也不移动任何文件")
    func dryRunTouchesNothing() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        try Fixture.worktrees(home)
        try Fixture.opsAndSessions(home)
        let module = Fixture.module(home, shell: Fixture.stubbedGitShell(home))
        let items = try await Fixture.scan(module).items
        let shell = MockShellExecutor()

        let report = try await Fixture.module(home, shell: shell).clean(items: items, dryRun: true)

        #expect(shell.executedCommands.isEmpty)
        #expect(report.failedItems.map(\.error) == [])
        #expect(report.successCount == items.count)
        #expect(items.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test("工作树目录在扫描后被替换时拒绝清理，也不调用 git")
    func replacedWorktreeIsRejectedBeforeGit() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        try Fixture.worktrees(home)
        let module = Fixture.module(home, shell: Fixture.stubbedGitShell(home))
        let item = try #require(try await Fixture.scan(module).items.first {
            $0.path == home.path(".codex/worktrees/clean-task")
        })
        try FileManager.default.moveItem(atPath: item.path, toPath: home.path("moved-away"))
        try FileManager.default.createDirectory(atPath: item.path, withIntermediateDirectories: true)
        let shell = MockShellExecutor()

        let report = try await Fixture.module(home, shell: shell).clean(items: [item], dryRun: false)

        #expect(shell.executedCommands.isEmpty)
        #expect(report.failedItems.map(\.reason) == [.identityChanged])
    }

    /// hub 下所有目标不存在的符号链接。
    static func danglingSymlinks(under root: String) -> [String] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(atPath: root) else { return [] }
        var dangling: [String] = []
        for case let relative as String in enumerator {
            let path = (root as NSString).appendingPathComponent(relative)
            guard let type = try? fm.attributesOfItem(atPath: path)[.type] as? FileAttributeType,
                  type == .typeSymbolicLink
            else { continue }
            if !fm.fileExists(atPath: path) { dangling.append(path) }
        }
        return dangling
    }
}
