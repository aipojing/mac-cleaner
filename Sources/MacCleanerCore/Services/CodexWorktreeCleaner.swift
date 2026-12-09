import Foundation

/// Codex 工作树目录的清理。
///
/// 每个条目先经 `Deleter` 试运行校验（允许根、身份未变、不是符号链接），
/// 通过后先看 `git status --porcelain --ignored`。输出含 `!!` 时不调用
/// `git worktree remove`（该命令会直接删掉被忽略的文件），目录移入废纸篓。
/// 没有被忽略文件时，对每个 git 检出执行
/// `git --git-dir <主仓库> worktree remove <检出>`（不带 `--force`：
/// 有未提交改动或未跟踪文件时 git 会拒绝），最后把剩下的目录交给 `Deleter`
/// 移入废纸篓。git 拒绝或主仓库无法定位时，检出随目录一起进废纸篓，
/// 并在报告说明里提示主仓库的工作树记录。
struct CodexWorktreeCleaner: Sendable {
    struct Outcome: Sendable {
        var deleted: [CleanedItem] = []
        var failed: [FailedItem] = []
        var notes: [String] = []
    }

    let shell: any ShellExecutor
    let deleter: Deleter

    static func removeArguments(commonGitDirectory: String, checkout: String) -> [String] {
        ["--git-dir", commonGitDirectory, "worktree", "remove", checkout]
    }

    func clean(items: [CleanableItem], dryRun: Bool) async -> Outcome {
        var outcome = Outcome()
        for item in items {
            let validation = deleter.delete(items: [item], module: .aiToolCaches, dryRun: true, useTrash: true)
            guard validation.failedItems.isEmpty else {
                outcome.failed += validation.failedItems
                continue
            }
            if dryRun {
                outcome.deleted += validation.deletedItems
                continue
            }
            let removal = await removeCheckouts(in: item.path)
            outcome.notes += removal.notes
            let report = deleter.delete(items: [item], module: .aiToolCaches, dryRun: false, useTrash: true)
            outcome.failed += report.failedItems
            outcome.deleted += report.deletedItems.map { cleaned in
                // 检出都已由 git 永久移除时，空间已真正释放；废纸篓里只剩空壳目录
                removal.allRemovedByGit
                    ? .permanentlyRemoved(path: cleaned.path, expectedSize: cleaned.expectedSize, verified: cleaned.verified)
                    : cleaned
            }
        }
        return outcome
    }

    private struct Removal {
        var allRemovedByGit: Bool
        var notes: [String]
    }

    private func removeCheckouts(in directory: String) async -> Removal {
        let checkouts = CodexWorktreeInspector.checkouts(in: directory)
        var removal = Removal(allRemovedByGit: !checkouts.isEmpty, notes: [])
        for checkout in checkouts {
            guard let common = checkout.commonGitDirectory else {
                removal.allRemovedByGit = false
                continue
            }
            if await checkoutHasIgnoredFiles(checkout.path) {
                removal.allRemovedByGit = false
                removal.notes.append(Self.ignoredFilesNote(checkout: checkout.path, common: common))
                continue
            }
            let failure = await runRemove(common: common, checkout: checkout.path)
            guard let failure else { continue }
            removal.allRemovedByGit = false
            removal.notes.append(
                "\(checkout.path)：git worktree remove 未成功（\(failure)），已随目录移入废纸篓；"
                    + "主仓库 \(common) 中的工作树记录可用 git worktree prune 清理"
            )
        }
        return removal
    }

    /// 状态里有被忽略的文件时返回 true。命令失败时返回 false，沿用原来的移除尝试。
    private func checkoutHasIgnoredFiles(_ checkout: String) async -> Bool {
        do {
            let output = try await shell.run(
                "git",
                arguments: CodexWorktreeStatusChecker.statusArguments(checkout: checkout)
            )
            return output.isSuccess && CodexWorktreeStatusChecker.containsIgnoredFile(output.stdout)
        } catch {
            return false
        }
    }

    private static func ignoredFilesNote(checkout: String, common: String) -> String {
        "\(checkout)：存在被忽略的文件，未执行 git worktree remove，目录已移入废纸篓；"
            + "主仓库 \(common) 中的工作树记录可用 git worktree prune 清理"
    }

    /// 执行 `git worktree remove`；成功返回 nil，失败返回原因。
    private func runRemove(common: String, checkout: String) async -> String? {
        do {
            let output = try await shell.run(
                "git",
                arguments: Self.removeArguments(commonGitDirectory: common, checkout: checkout)
            )
            return output.isSuccess ? nil : ContainerRuntimeScanner.summary(of: output)
        } catch {
            return "\(error)"
        }
    }
}
