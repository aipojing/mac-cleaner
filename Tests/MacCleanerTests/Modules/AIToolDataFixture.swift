import Foundation
import Testing
@testable import MacCleanerCore

/// M6 AI 工具数据的夹具：Codex 工作树 / 工作产出 / 会话、Claude 项目会话、
/// HuggingFace 模型。只在临时主目录里创建，不触碰真实主目录。
enum AIToolDataFixture {
    static let cleanCheckout = ".codex/worktrees/clean-task/repo"
    static let dirtyCheckout = ".codex/worktrees/dirty-task/repo"

    /// 三个工作树（无改动、有改动、非 git 目录）+ 一个只有名称文件的空壳。
    static func worktrees(_ home: TemporaryHome) throws {
        try write(home, ".codex/worktrees/clean-task/.codex-worktree-name", "clean-task")
        try write(home, "\(cleanCheckout)/.git", "gitdir: \(home.path("main/.git/worktrees/clean"))\n")
        try write(home, "\(cleanCheckout)/src.txt", "clean")
        try write(home, ".codex/worktrees/dirty-task/.codex-worktree-name", "dirty-task")
        try write(home, "\(dirtyCheckout)/.git", "gitdir: \(home.path("main/.git/worktrees/dirty"))\n")
        try write(home, "\(dirtyCheckout)/src.txt", "dirty")
        try write(home, ".codex/worktrees/plain-task/notes.txt", "not a git checkout")
        try write(home, ".codex/worktrees/shell-only/.codex-worktree-name", "shell-only")
        // 主仓库的工作树管理目录：commondir 指回主仓库的 .git
        try write(home, "main/.git/worktrees/clean/commondir", "../..\n")
        try write(home, "main/.git/worktrees/dirty/commondir", "../..\n")
    }

    static func statusCommand(_ home: TemporaryHome, _ checkout: String) -> String {
        "git --no-optional-locks -C \(home.path(checkout)) status --porcelain --ignored"
    }

    static func stubbedGitShell(_ home: TemporaryHome) -> MockShellExecutor {
        let shell = MockShellExecutor()
        shell.setResponse(for: statusCommand(home, cleanCheckout), stdout: "")
        shell.setResponse(for: statusCommand(home, dirtyCheckout), stdout: " M src.txt\n")
        return shell
    }

    static func opsAndSessions(_ home: TemporaryHome) throws {
        for name in ["handoff-a", "evidence-b", "loadtest-c"] {
            try write(home, ".codex/ops/\(name)/report.md", "work \(name)")
        }
        try write(home, ".codex/sessions/2026/10/01/rollout-a.jsonl", "{}")
        try write(home, ".codex/sessions/2026/11/02/rollout-b.jsonl", "{}")
        try write(home, ".codex/sessions/2026/notes/readme.txt", "not a month")
    }

    static func claudeProjects(_ home: TemporaryHome) throws {
        try write(home, ".claude/projects/-Users-x-alpha/a.jsonl", "{}")
        try write(home, ".claude/projects/-Users-x-beta/b.jsonl", "{}")
        try write(home, ".claude/.cache/stale.bin", "cache")
        try write(home, ".claude/settings.json", "{}")
    }

    /// HuggingFace 模型：blobs 存内容，snapshots 里是指向 ../../blobs 的相对符号链接。
    static func huggingFaceModel(_ home: TemporaryHome, name: String) throws {
        let model = ".cache/huggingface/hub/models--\(name)"
        try write(home, "\(model)/blobs/abc123", "weights")
        try write(home, "\(model)/refs/main", "rev1")
        let snapshot = home.path("\(model)/snapshots/rev1")
        try FileManager.default.createDirectory(atPath: snapshot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: snapshot + "/model.safetensors",
            withDestinationPath: "../../blobs/abc123"
        )
    }

    static func write(_ home: TemporaryHome, _ relative: String, _ content: String) throws {
        let path = home.path(relative)
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try content.write(toFile: path, atomically: true, encoding: .utf8)
    }

    static func module(
        _ home: TemporaryHome,
        shell: any ShellExecutor = UnavailableShellExecutor(),
        trash: FixtureTrash? = nil
    ) -> AIToolCachesModule {
        AIToolCachesModule(
            homeDirectory: home.url,
            shell: shell,
            deletionExecutor: (trash ?? FixtureTrash(root: home.path("FixtureTrash"))).executor
        )
    }

    static func scan(_ module: AIToolCachesModule) async throws -> ScanResult {
        try await module.scan(context: moduleScanContext(for: module))
    }
}
