import Foundation

/// AI 工具数据条目的事实标签。
public enum AIToolDataTags {
    /// Codex 工作树目录（`~/.codex/worktrees/<名称>`）。
    public static let codexWorktree = "codex-worktree"
    /// 工作树中至少一个检出有未提交改动。
    public static let uncommittedChanges = "uncommitted-changes"
    /// 未能确认工作树状态（git 不可用、失败或超时）。
    public static let gitStatusUnknown = "git-status-unknown"
    /// 用户的工作产出（`~/.codex/ops/<任务>`），不是缓存。
    public static let userWork = "user-work"
    /// 会话记录（Codex 会话月份、归档会话、Claude Code 项目会话）。
    public static let sessionHistory = "session-history"
    /// HuggingFace 模型缓存。
    public static let modelCache = "model-cache"
    /// manifest 里的整目录用户数据（配置、登录态或模型），不是可丢弃缓存。
    public static let toolData = "tool-data"

    /// 带任一标签的条目不具备批量资格，只能在图形界面逐项勾选。
    public static let restricted: Set<String> = [
        userWork, sessionHistory, uncommittedChanges, gitStatusUnknown, toolData,
    ]
}

/// 按条目列出的 AI 工具数据类别。
public enum AIToolDataKind: String, Sendable, CaseIterable {
    case codexWorktree = "codex-worktree"
    case codexOps = "codex-ops"
    case codexSessionMonth = "codex-session-month"
    case codexArchivedSessions = "codex-archived-sessions"
    case claudeProject = "claude-project"
    case huggingFaceModel = "huggingface-model"
}

/// AI 工具数据的位置与路径形状：扫描、删除策略与清理前的重新校验共用。
///
/// 容器目录（如 `~/.codex/ops`）本身不是条目，只有其下符合形状的子目录才是；
/// 清理前按 `kind(of:)` 重新校验，不符合任何形状的路径拒绝删除。
public struct AIToolDataLayout: Sendable {
    public let home: String

    public init(home: String) {
        // 与 CandidateMerger 一致使用 standardizingPath，保证合并后的条目路径仍能匹配
        self.home = (home as NSString).standardizingPath
    }

    public var codexWorktrees: String { "\(home)/.codex/worktrees" }
    public var codexOps: String { "\(home)/.codex/ops" }
    public var codexSessions: String { "\(home)/.codex/sessions" }
    public var codexArchivedSessions: String { "\(home)/.codex/archived_sessions" }
    public var claudeProjects: String { "\(home)/.claude/projects" }
    public var huggingFaceHub: String { "\(home)/.cache/huggingface/hub" }

    static let huggingFaceModelPrefix = "models--"

    /// 按子目录列条目的容器目录：本身不可删除（删除策略里作为受保护的精确路径）。
    public var containers: [String] {
        [codexWorktrees, codexOps, codexSessions, claudeProjects, huggingFaceHub]
    }

    /// 删除策略的允许根：容器目录与整目录条目。
    public var allowedRoots: [String] {
        containers + [codexArchivedSessions]
    }

    /// 共享快照根：所有条目都在这些目录之内。
    public var snapshotRoots: [String] {
        allowedRoots
    }

    /// 路径符合哪一类条目的形状；不符合任何形状时返回 nil。只做字面比较。
    public func kind(of path: String) -> AIToolDataKind? {
        let normalized = (path as NSString).standardizingPath
        if normalized == codexArchivedSessions { return .codexArchivedSessions }
        let parent = (normalized as NSString).deletingLastPathComponent
        let name = (normalized as NSString).lastPathComponent
        guard Self.isPlainName(name) else { return nil }
        switch parent {
        case codexWorktrees: return .codexWorktree
        case codexOps: return .codexOps
        case claudeProjects: return .claudeProject
        case huggingFaceHub:
            return Self.isHuggingFaceModelName(name) ? .huggingFaceModel : nil
        default:
            let grandparent = (parent as NSString).deletingLastPathComponent
            let year = (parent as NSString).lastPathComponent
            guard grandparent == codexSessions, Self.isYear(year), Self.isMonth(name) else { return nil }
            return .codexSessionMonth
        }
    }

    static func isHuggingFaceModelName(_ name: String) -> Bool {
        name.hasPrefix(huggingFaceModelPrefix) && name.count > huggingFaceModelPrefix.count
    }

    /// `models--org--name` → `org/name`。
    static func huggingFaceModelDisplayName(_ name: String) -> String {
        String(name.dropFirst(huggingFaceModelPrefix.count))
            .replacingOccurrences(of: "--", with: "/")
    }

    static func isYear(_ name: String) -> Bool {
        name.count == 4 && name.allSatisfy(\.isASCIIDigit)
    }

    static func isMonth(_ name: String) -> Bool {
        guard name.count == 2, name.allSatisfy(\.isASCIIDigit), let value = Int(name) else { return false }
        return (1...12).contains(value)
    }

    private static func isPlainName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/")
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
