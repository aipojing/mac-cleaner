import Foundation
import Darwin

/// Codex 工作树目录（`~/.codex/worktrees/<名称>`）里的一个 git 检出。
struct CodexWorktreeCheckout: Sendable, Equatable {
    /// 检出目录（直接子目录，含 `.git` 文件）。
    let path: String
    /// 主仓库的 git 公共目录；无法定位时为 nil（清理时直接删除目录）。
    let commonGitDirectory: String?
}

/// 工作树目录的只读检查：列出其中的 git 检出、定位主仓库。
enum CodexWorktreeInspector {
    /// Codex 在每个工作树目录里写入的名称文件。
    static let nameMarker = ".codex-worktree-name"

    /// 目录里除名称文件外没有任何内容（工作树已被移除后留下的空壳）。
    static func isEmptyShell(_ directory: String) -> Bool {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return false }
        return entries.allSatisfy { $0 == nameMarker }
    }

    /// 直接子目录中的 git 工作树检出：子目录本身是真实目录（不是符号链接），
    /// 且其中的 `.git` 是以 `gitdir:` 开头的普通文件。
    static func checkouts(in directory: String) -> [CodexWorktreeCheckout] {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return [] }
        return entries.sorted().compactMap { name in
            let path = (directory as NSString).appendingPathComponent(name)
            guard isRealDirectory(path), let gitdir = gitdir(ofCheckout: path) else { return nil }
            return CodexWorktreeCheckout(path: path, commonGitDirectory: commonGitDirectory(gitdir: gitdir))
        }
    }

    /// 读取检出里 `.git` 文件指向的工作树管理目录。
    static func gitdir(ofCheckout checkout: String) -> String? {
        let dotGit = (checkout as NSString).appendingPathComponent(".git")
        guard isRegularFile(dotGit),
              let content = try? String(contentsOfFile: dotGit, encoding: .utf8)
        else { return nil }
        let line = content.split(separator: "\n").first.map(String.init) ?? ""
        let prefix = "gitdir:"
        guard line.hasPrefix(prefix) else { return nil }
        let value = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return nil }
        return value.hasPrefix("/") ? value : (checkout as NSString).appendingPathComponent(value)
    }

    /// 由工作树管理目录的 `commondir` 文件得到主仓库的 git 公共目录；
    /// 管理目录或公共目录不存在时返回 nil。
    static func commonGitDirectory(gitdir: String) -> String? {
        let commondirFile = (gitdir as NSString).appendingPathComponent("commondir")
        guard let content = try? String(contentsOfFile: commondirFile, encoding: .utf8) else { return nil }
        let value = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        let joined = value.hasPrefix("/") ? value : (gitdir as NSString).appendingPathComponent(value)
        let resolved = (joined as NSString).standardizingPath
        return isRealDirectory(resolved) ? resolved : nil
    }

    private static func isRealDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    private static func isRegularFile(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }
}

/// 工作树状态：全部检出干净、至少一个有改动，或无法确认。
enum CodexWorktreeStatus: Sendable, Equatable {
    case clean
    case uncommittedChanges
    case unknown
}

/// 扫描时用 `git status --porcelain --ignored` 判断工作树是否有未提交改动，
/// 以及是否有被忽略的文件。只读：带 `--no-optional-locks`，不刷新索引文件。
struct CodexWorktreeStatusChecker: Sendable {
    let shell: any ShellExecutor

    static func statusArguments(checkout: String) -> [String] {
        ["--no-optional-locks", "-C", checkout, "status", "--porcelain", "--ignored"]
    }

    /// `git status --porcelain --ignored` 里被忽略的路径以 `!!` 开头。
    static func containsIgnoredFile(_ stdout: String) -> Bool {
        stdout.split(whereSeparator: \.isNewline).contains { isIgnoredStatusLine($0) }
    }

    /// 被忽略的文件单独出现时不算未提交改动；其余非空行仍算。
    static func hasUncommittedChange(_ stdout: String) -> Bool {
        stdout.split(whereSeparator: \.isNewline).contains { line in
            !isIgnoredStatusLine(line)
                && !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private static func isIgnoredStatusLine(_ line: Substring) -> Bool {
        line.hasPrefix("!! ") || line == "!!"
    }

    func status(of checkouts: [CodexWorktreeCheckout]) async throws -> (CodexWorktreeStatus, [ScanIssue]) {
        var issues: [ScanIssue] = []
        var dirty = false
        for checkout in checkouts {
            try Task.checkCancellation()
            do {
                let output = try await shell.run("git", arguments: Self.statusArguments(checkout: checkout.path))
                if !output.isSuccess {
                    issues.append(ScanIssue(
                        path: checkout.path,
                        reason: .readFailed,
                        message: "git status 失败：\(ContainerRuntimeScanner.summary(of: output))"
                    ))
                } else if Self.hasUncommittedChange(output.stdout) {
                    dirty = true
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let timeout as ShellCommandTimeoutError {
                issues.append(ScanIssue(path: checkout.path, reason: .timedOut, message: "\(timeout)，工作树状态未知"))
            } catch {
                issues.append(ScanIssue(
                    path: checkout.path,
                    reason: .commandUnavailable,
                    message: "无法执行 git status，工作树状态未知：\(error)"
                ))
            }
        }
        if dirty { return (.uncommittedChanges, issues) }
        return (issues.isEmpty ? .clean : .unknown, issues)
    }
}
