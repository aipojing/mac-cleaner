import Foundation
import Testing
@testable import MacCleanerCore

/// 用真实 git 在临时目录里建主仓库与工作树，验证扫描判定与
/// `git worktree remove` 清理路径。全部在夹具内进行。
@Suite("Codex 工作树：真实 git")
struct CodexWorktreeGitIntegrationTests {
    private struct Repository {
        let home: TemporaryHome
        var main: String { home.path("main") }
        func checkout(_ task: String) -> String { home.path(".codex/worktrees/\(task)/repo") }
    }

    @discardableResult
    private func git(_ arguments: [String]) async throws -> ShellOutput {
        let output = try await ProcessRunner().run("git", arguments: arguments)
        try #require(output.isSuccess, "git \(arguments.joined(separator: " ")): \(output.stderr)")
        return output
    }

    private func makeRepository() async throws -> Repository {
        let home = try TemporaryHome.fixture(files: ["main/README.md": "main"])
        let repo = Repository(home: home)
        try await git(["-C", repo.main, "init", "-q"])
        try await git(["-C", repo.main, "add", "README.md"])
        try await git(["-C", repo.main, "-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "-m", "init"])
        for task in ["clean-task", "dirty-task"] {
            try AIToolDataFixture.write(home, ".codex/worktrees/\(task)/.codex-worktree-name", task)
            try await git(["-C", repo.main, "worktree", "add", "-q", "-b", task, repo.checkout(task)])
        }
        try "changed".write(toFile: repo.checkout("dirty-task") + "/README.md", atomically: true, encoding: .utf8)
        return repo
    }

    private func worktreeList(_ repo: Repository) async throws -> String {
        try await git(["-C", repo.main, "worktree", "list", "--porcelain"]).stdout
    }

    @Test("扫描用 git status 区分有无改动；清理干净的工作树经 git 移除并注销")
    func cleanWorktreeIsRemovedThroughGit() async throws {
        let repo = try await makeRepository()
        defer { repo.home.remove() }
        let module = AIToolDataFixture.module(repo.home, shell: ProcessRunner())

        let items = try await AIToolDataFixture.scan(module).items
        let clean = try #require(items.first { $0.path == repo.home.path(".codex/worktrees/clean-task") })
        let dirty = try #require(items.first { $0.path == repo.home.path(".codex/worktrees/dirty-task") })
        #expect(!clean.evidenceTags.contains(AIToolDataTags.uncommittedChanges))
        #expect(dirty.evidenceTags.contains(AIToolDataTags.uncommittedChanges))

        let report = try await module.clean(items: [clean], dryRun: false)

        #expect(report.failedItems.map(\.error) == [])
        #expect(report.notes.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: clean.path))
        let list = try await worktreeList(repo)
        #expect(!list.contains(repo.checkout("clean-task")))
        #expect(list.contains(repo.checkout("dirty-task")))
    }

    @Test("有未提交改动的工作树：git 拒绝移除，目录移入废纸篓保留改动，报告给出说明")
    func dirtyWorktreeIsPreservedInTrash() async throws {
        let repo = try await makeRepository()
        defer { repo.home.remove() }
        let trash = FixtureTrash(root: repo.home.path("FixtureTrash"))
        let module = AIToolDataFixture.module(repo.home, shell: ProcessRunner(), trash: trash)
        let dirty = try #require(try await AIToolDataFixture.scan(module).items.first {
            $0.path == repo.home.path(".codex/worktrees/dirty-task")
        })

        let report = try await module.clean(items: [dirty], dryRun: false)

        #expect(report.successCount == 1)
        #expect(report.deletedItems.first?.movedToTrash == true)
        #expect(!report.notes.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dirty.path))
        let trashed = try FileManager.default.contentsOfDirectory(atPath: trash.root)
        let moved = try #require(trashed.first { $0.hasSuffix("dirty-task") })
        let content = try String(contentsOfFile: "\(trash.root)/\(moved)/repo/README.md", encoding: .utf8)
        #expect(content == "changed")
    }
}
