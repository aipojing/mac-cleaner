import Foundation
import Darwin

/// 一次发现阶段遍历的结果。
public struct ProjectArtifactDiscoveryResult: Sendable {
    public let matches: [ProjectArtifactMatch]
    /// fts 读到的条目数（不含目录的后序回访）。命中目录内部不会被读取。
    public let visitedEntryCount: Int

    public init(matches: [ProjectArtifactMatch], visitedEntryCount: Int) {
        self.matches = matches
        self.visitedEntryCount = visitedEntryCount
    }
}

/// 项目构建产物发现阶段：对一个扫描根做一次 fts 遍历。
///
/// - 跳过 `.git`、`.svn`、`.hg`；
/// - 主目录的直接子目录中跳过 `Library`、`.Trash` 与全部隐藏目录
///   （它们归开发者缓存与 AI 工具模块管）；
/// - 只有目录名出现在规则表里时才做证据检查，其余目录零额外系统调用；
/// - 命中后记录并 `FTS_SKIP`，不进入该目录。
public struct ProjectArtifactDiscovery: Sendable {
    static let versionControlDirectories: Set<String> = [".git", ".svn", ".hg"]
    static let homeSkippedDirectories: Set<String> = ["Library", ".Trash"]

    private let home: String
    private let executor: FileTraversalExecutor

    public init(home: String) {
        self.init(home: home, executor: .shared)
    }

    package init(home: String, executor: FileTraversalExecutor) {
        self.home = ProjectRootValidator.canonical(home)
        self.executor = executor
    }

    public func discover(root: String) async throws -> ProjectArtifactDiscoveryResult {
        try await executor.run { cancellation in
            try traverse(root: root, cancellation: cancellation)
        }
    }

    private func traverse(
        root: String,
        cancellation: TraversalCancellationToken
    ) throws -> ProjectArtifactDiscoveryResult {
        guard let cPath = strdup(root) else {
            return ProjectArtifactDiscoveryResult(matches: [], visitedEntryCount: 0)
        }
        defer { free(cPath) }
        var paths: [UnsafeMutablePointer<CChar>?] = [cPath, nil]
        // 每个根各自一次遍历，各自使用 FTS_XDEV（根可以位于外接卷上）
        guard let fts = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else {
            return ProjectArtifactDiscoveryResult(matches: [], visitedEntryCount: 0)
        }
        defer { fts_close(fts) }
        executor.noteRootOpened(root)

        let progress = ScanProgress.shared
        var matches: [ProjectArtifactMatch] = []
        var visited = 0
        while let entry = fts_read(fts) {
            executor.didReadTraversalEntry(cancellation)
            try cancellation.checkCancellation()
            let info = Int32(entry.pointee.fts_info)
            guard info != FTS_DP else { continue }
            visited += 1
            guard info == FTS_D, entry.pointee.fts_level > 0 else { continue }

            let path = String(cString: entry.pointee.fts_path)
            switch Self.decision(home: home, directory: path) {
            case .skip:
                fts_set(fts, entry, FTS_SKIP)
            case .match(let match):
                matches.append(match)
                fts_set(fts, entry, FTS_SKIP)
            case .descend:
                progress.report(path: path)
            }
        }
        return ProjectArtifactDiscoveryResult(matches: matches, visitedEntryCount: visited)
    }

    package enum Decision {
        case skip
        case match(ProjectArtifactMatch)
        case descend
    }

    /// 目录判定与单独遍历共用。`home` 必须已经是规范路径。
    package static func decision(home: String, directory path: String) -> Decision {
        let name = (path as NSString).lastPathComponent
        if versionControlDirectories.contains(name) {
            return .skip
        }
        if homeSkippedDirectories.contains(name) || name.hasPrefix(".") {
            if (path as NSString).deletingLastPathComponent == home {
                return .skip
            }
        }
        guard ProjectArtifactRules.directoryNames.contains(name) else { return .descend }
        if let match = ProjectArtifactRules.match(artifactPath: path) {
            return .match(match)
        }
        return .descend
    }
}
