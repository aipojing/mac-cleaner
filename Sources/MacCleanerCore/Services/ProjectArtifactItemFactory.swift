import Foundation
import Darwin

/// 项目构建产物条目的纯事实构造：活动时间、陈旧标签、显示名与
/// Rust `incremental` 子目录定位。不做测量，不做删除判断。
public struct ProjectArtifactItemFactory: Sendable {
    /// 陈旧标签阈值（天）：超过 N 天加 `stale-Nd`。
    public static let staleThresholdDays = [7, 30, 90]
    /// 超过该天数时在显示名后追加“（N 天未活动）”。
    public static let staleHintDays = 7
    static let secondsPerDay: TimeInterval = 86_400

    public let now: Date

    public init(now: Date) {
        self.now = now
    }

    /// 父条目：`<项目目录名>/<产物目录名>`，后接陈旧提示。
    func parentItem(match: ProjectArtifactMatch, size: Int64, activity: Date?) -> CleanableItem {
        let artifactName = (match.artifactPath as NSString).lastPathComponent
        let days = inactiveDays(since: activity)
        let hint = days.map { $0 > Self.staleHintDays ? "（\($0) 天未活动）" : "" } ?? ""
        return CleanableItem(
            path: match.artifactPath,
            displayName: "\(Self.projectName(of: match))/\(artifactName)\(hint)",
            size: size,
            category: .projectArtifacts,
            subcategory: match.ecosystem,
            evidenceTags: baseTags(ecosystem: match.ecosystem, days: days),
            allocatedSize: size,
            lastActivityDate: activity
        )
    }

    /// `incremental` 子条目：显示名为 `<项目目录名>/target/<相对路径>`，
    /// 标签在父条目基础上加 `cargo-incremental` 与 `sub-artifact`，活动时间与父条目相同。
    func incrementalItem(
        match: ProjectArtifactMatch,
        incrementalPath: String,
        size: Int64,
        activity: Date?
    ) -> CleanableItem {
        let relative = String(incrementalPath.dropFirst(match.artifactPath.count))
        let tags = baseTags(ecosystem: match.ecosystem, days: inactiveDays(since: activity))
            + [ProjectArtifactRules.incrementalTag, ProjectArtifactRules.subArtifactTag]
        return CleanableItem(
            path: incrementalPath,
            displayName: "\(Self.projectName(of: match))/target\(relative)",
            size: size,
            category: .projectArtifacts,
            subcategory: match.ecosystem,
            evidenceTags: tags,
            allocatedSize: size,
            lastActivityDate: activity
        )
    }

    func inactiveDays(since date: Date?) -> Int? {
        guard let date else { return nil }
        return max(0, Int(now.timeIntervalSince(date) / Self.secondsPerDay))
    }

    private func baseTags(ecosystem: String, days: Int?) -> [String] {
        let stale = Self.staleThresholdDays
            .filter { threshold in (days ?? 0) > threshold }
            .map { "stale-\($0)d" }
        return ["build-artifact", "rebuildable", ecosystem] + stale
    }

    static func projectName(of match: ProjectArtifactMatch) -> String {
        ((match.artifactPath as NSString).deletingLastPathComponent as NSString).lastPathComponent
    }

    // MARK: - 活动时间

    /// 项目最近活动时间：清单文件、产物目录、`.git/index`（存在时）三者修改时间的最大值。
    /// `.git` 从项目目录向上查找，最远到扫描根。
    public static func activityDate(for match: ProjectArtifactMatch, scanRoot: String) -> Date? {
        let project = (match.artifactPath as NSString).deletingLastPathComponent
        let dates = [
            modificationDate(match.evidencePath, followLinks: true),
            modificationDate(match.artifactPath, followLinks: false),
            gitIndexDate(from: project, scanRoot: scanRoot),
        ]
        return dates.compactMap { $0 }.max()
    }

    private static func gitIndexDate(from project: String, scanRoot: String) -> Date? {
        var directory = project
        while true {
            let gitPath = (directory as NSString).appendingPathComponent(".git")
            if modificationDate(gitPath, followLinks: false) != nil {
                return modificationDate((gitPath as NSString).appendingPathComponent("index"), followLinks: true)
            }
            let parent = (directory as NSString).deletingLastPathComponent
            guard directory != scanRoot, parent != directory, directory.count > scanRoot.count else {
                return nil
            }
            directory = parent
        }
    }

    static func modificationDate(_ path: String, followLinks: Bool) -> Date? {
        var st = stat()
        let status = followLinks ? stat(path, &st) : lstat(path, &st)
        guard status == 0 else { return nil }
        let seconds = TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000
        return Date(timeIntervalSince1970: seconds)
    }

    // MARK: - incremental 定位

    /// 只向下查两层：`target/<profile>/incremental` 与
    /// `target/<三元组>/<profile>/incremental`，不做递归搜索。
    public static func incrementalDirectories(in target: String) -> [String] {
        var found: [String] = []
        for child in subdirectories(of: target) {
            let direct = (child as NSString).appendingPathComponent(ProjectArtifactRules.incrementalDirectoryName)
            if isRealDirectory(direct) { found.append(direct) }
            for grandchild in subdirectories(of: child) {
                let nested = (grandchild as NSString)
                    .appendingPathComponent(ProjectArtifactRules.incrementalDirectoryName)
                if isRealDirectory(nested) { found.append(nested) }
            }
        }
        return found.sorted()
    }

    private static func subdirectories(of path: String) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        return names
            .filter { $0 != ProjectArtifactRules.incrementalDirectoryName }
            .map { (path as NSString).appendingPathComponent($0) }
            .filter(isRealDirectory)
    }

    /// 目录且不是符号链接。
    static func isRealDirectory(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }
}
