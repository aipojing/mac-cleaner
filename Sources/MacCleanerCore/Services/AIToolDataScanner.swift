import Foundation

/// 按条目扫描 AI 工具数据：Codex 工作树 / 工作产出 / 会话、Claude Code 项目会话、
/// HuggingFace 模型。路径形状来自 `AIToolDataLayout`，测量走共享快照。
/// 不可读的容器目录与测量不完整的位置写入 issues，取消照常传播。
struct AIToolDataScanner: Sendable {
    let layout: AIToolDataLayout
    let statusChecker: CodexWorktreeStatusChecker

    func scan(context: ScanContext) async throws -> SubscanOutcome {
        var outcome = SubscanOutcome()
        outcome = outcome.appending(try await scanWorktrees(context: context))
        outcome = outcome.appending(try await measure(
            Self.childDirectories(of: layout.codexOps),
            context: context,
            makeItem: opsItem
        ))
        outcome = outcome.appending(try await measure(sessionMonths(), context: context, makeItem: sessionItem))
        outcome = outcome.appending(try await measure(
            [layout.codexArchivedSessions].filter(Self.isDirectory),
            context: context,
            makeItem: archivedItem
        ))
        outcome = outcome.appending(try await measure(
            Self.childDirectories(of: layout.claudeProjects),
            context: context,
            makeItem: claudeItem
        ))
        let models = Self.childDirectories(of: layout.huggingFaceHub).filter {
            AIToolDataLayout.isHuggingFaceModelName(($0 as NSString).lastPathComponent)
        }
        outcome = outcome.appending(try await measure(models, context: context, makeItem: modelItem))
        let listingIssues = layout.containers.compactMap(SubscanSupport.listingIssue(at:))
        return outcome.appending(SubscanOutcome(issues: listingIssues))
    }

    // MARK: - 工作树

    private func scanWorktrees(context: ScanContext) async throws -> SubscanOutcome {
        var items: [CleanableItem] = []
        var issues: [ScanIssue] = []
        for directory in Self.childDirectories(of: layout.codexWorktrees)
        where !CodexWorktreeInspector.isEmptyShell(directory) {
            let measured = try await SubscanSupport.measure(directory, context: context)
            if let issue = measured.issue { issues.append(issue) }
            guard measured.size > 0 else { continue }
            let checkouts = CodexWorktreeInspector.checkouts(in: directory)
            let (status, statusIssues) = try await statusChecker.status(of: checkouts)
            issues += statusIssues
            items.append(worktreeItem(directory, size: measured.size, status: status))
        }
        return SubscanOutcome(items: items, issues: issues)
    }

    private func worktreeItem(_ path: String, size: Int64, status: CodexWorktreeStatus) -> CleanableItem {
        let name = (path as NSString).lastPathComponent
        var tags = ["ai-tool", "codex", AIToolDataTags.codexWorktree]
        var suffix = ""
        switch status {
        case .clean:
            break
        case .uncommittedChanges:
            tags.append(AIToolDataTags.uncommittedChanges)
            suffix = "（有未提交改动）"
        case .unknown:
            tags.append(AIToolDataTags.gitStatusUnknown)
            suffix = "（未能确认是否有未提交改动）"
        }
        return CleanableItem(
            path: path,
            displayName: "Codex 工作树 \(name)\(suffix)",
            size: size,
            category: .aiToolCaches,
            subcategory: "codex",
            evidenceTags: tags
        )
    }

    // MARK: - 其他条目

    private func opsItem(_ path: String, size: Int64) -> CleanableItem {
        let name = (path as NSString).lastPathComponent
        let date = Self.modificationDate(of: path).map { "（修改于 \(Self.dayString($0))）" } ?? ""
        return CleanableItem(
            path: path,
            displayName: "Codex 工作产出 \(name)\(date)",
            size: size,
            category: .aiToolCaches,
            subcategory: "codex",
            evidenceTags: ["ai-tool", "codex", AIToolDataTags.userWork]
        )
    }

    private func sessionItem(_ path: String, size: Int64) -> CleanableItem {
        let month = (path as NSString).lastPathComponent
        let year = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        return CleanableItem(
            path: path,
            displayName: "Codex 会话记录 \(year)-\(month)",
            size: size,
            category: .aiToolCaches,
            subcategory: "codex",
            evidenceTags: ["ai-tool", "codex", AIToolDataTags.sessionHistory]
        )
    }

    private func archivedItem(_ path: String, size: Int64) -> CleanableItem {
        CleanableItem(
            path: path,
            displayName: "Codex 归档会话 (archived_sessions)",
            size: size,
            category: .aiToolCaches,
            subcategory: "codex",
            evidenceTags: ["ai-tool", "codex", AIToolDataTags.sessionHistory]
        )
    }

    private func claudeItem(_ path: String, size: Int64) -> CleanableItem {
        CleanableItem(
            path: path,
            displayName: "Claude Code 会话记录 \((path as NSString).lastPathComponent)",
            size: size,
            category: .aiToolCaches,
            subcategory: "claude",
            evidenceTags: ["ai-tool", "claude", AIToolDataTags.sessionHistory]
        )
    }

    private func modelItem(_ path: String, size: Int64) -> CleanableItem {
        let name = AIToolDataLayout.huggingFaceModelDisplayName((path as NSString).lastPathComponent)
        return CleanableItem(
            path: path,
            displayName: "HuggingFace 模型 \(name)",
            size: size,
            category: .aiToolCaches,
            subcategory: "huggingface",
            evidenceTags: ["cache", "ai-tool", "huggingface", AIToolDataTags.modelCache]
        )
    }

    // MARK: - 辅助

    private func measure(
        _ paths: [String],
        context: ScanContext,
        makeItem: (String, Int64) -> CleanableItem
    ) async throws -> SubscanOutcome {
        try await SubscanSupport.measuredItems(paths, context: context) { makeItem($0, $1) }
    }

    /// `~/.codex/sessions/<年>/<月>`：只取四位年份与两位月份目录。
    private func sessionMonths() -> [String] {
        Self.childDirectories(of: layout.codexSessions)
            .filter { AIToolDataLayout.isYear(($0 as NSString).lastPathComponent) }
            .flatMap(Self.childDirectories(of:))
            .filter { AIToolDataLayout.isMonth(($0 as NSString).lastPathComponent) }
    }

    /// 直接子目录（不跟随符号链接），按名称排序。
    static func childDirectories(of directory: String) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return [] }
        return names.sorted()
            .map { (directory as NSString).appendingPathComponent($0) }
            .filter(isDirectory)
    }

    private static func isDirectory(_ path: String) -> Bool {
        let type = (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
        return type == .typeDirectory
    }

    private static func modificationDate(of path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    /// 本地时区的 `yyyy-MM-dd`。
    private static func dayString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
