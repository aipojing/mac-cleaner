import Foundation
import Testing
@testable import MacCleanerCore

/// S-13：被 git 忽略的文件不能被 `git worktree remove` 直接删掉。
@Suite("Codex 工作树：被忽略的文件")
struct CodexWorktreeIgnoredFileTests {
    private typealias Fixture = AIToolDataFixture

    private func commandLines(_ shell: MockShellExecutor) -> [String] {
        shell.executedCommands.map { ([$0.command] + $0.arguments).joined(separator: " ") }
    }

    private func statusCommand(_ home: TemporaryHome, _ checkout: String) -> String {
        "git --no-optional-locks -C \(home.path(checkout)) status --porcelain --ignored"
    }

    private func removeCommand(_ home: TemporaryHome, _ checkout: String) -> String {
        "git --git-dir \(home.path("main/.git")) worktree remove \(home.path(checkout))"
    }

    private func scannedCleanItem(_ home: TemporaryHome) async throws -> CleanableItem {
        let module = Fixture.module(home, shell: Fixture.stubbedGitShell(home))
        return try #require(try await Fixture.scan(module).items.first {
            $0.path == home.path(".codex/worktrees/clean-task")
        })
    }

    @Test("状态输出含 !! 时不调用 worktree remove，目录进废纸篓")
    func ignoredFilesGoToTrashWithoutWorktreeRemove() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        try Fixture.worktrees(home)
        let item = try await scannedCleanItem(home)
        let shell = MockShellExecutor()
        let status = statusCommand(home, Fixture.cleanCheckout)
        let remove = removeCommand(home, Fixture.cleanCheckout)
        shell.setResponse(for: status, stdout: "!! .env\n")
        shell.setResponse(for: remove, stdout: "")

        let report = try await Fixture.module(home, shell: shell).clean(items: [item], dryRun: false)

        #expect(commandLines(shell) == [status])
        #expect(!commandLines(shell).contains(remove))
        #expect(report.deletedItems.first?.movedToTrash == true)
        #expect(report.notes.contains { note in
            note.contains("忽略") && note.contains("git worktree prune")
        })
        #expect(!FileManager.default.fileExists(atPath: item.path))
    }

    @Test("状态输出为空时仍经 git worktree remove 清理")
    func emptyStatusStillRemovesThroughGit() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        try Fixture.worktrees(home)
        let item = try await scannedCleanItem(home)
        let shell = MockShellExecutor()
        let status = statusCommand(home, Fixture.cleanCheckout)
        let remove = removeCommand(home, Fixture.cleanCheckout)
        shell.setResponse(for: status, stdout: "")
        shell.setResponse(for: remove, stdout: "")

        let report = try await Fixture.module(home, shell: shell).clean(items: [item], dryRun: false)

        #expect(commandLines(shell) == [status, remove])
        #expect(report.failedItems.map(\.error) == [])
        #expect(report.notes.isEmpty)
        #expect(report.deletedItems.first?.movedToTrash == false)
        #expect(!FileManager.default.fileExists(atPath: item.path))
    }
}
