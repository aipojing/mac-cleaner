import Foundation
import Darwin

/// 一次扫描实际使用的扫描根，以及被丢弃的配置项。
public struct ProjectRootResolution: Sendable, Equatable {
    public let roots: [String]
    public let issues: [ScanIssue]

    public init(roots: [String], issues: [ScanIssue]) {
        self.roots = roots
        self.issues = issues
    }
}

/// 扫描根校验：必须是已存在的绝对路径目录，且不能是 `/`、`/System`、
/// `/usr`、`~/Library` 或它们的子路径（`/` 只禁止自身）。
/// 互相包含的根只保留最外层。
public enum ProjectRootValidator {
    public static func resolve(_ rawRoots: [String], home: String) -> ProjectRootResolution {
        let forbiddenSubtrees = ["/System", "/usr", canonical(home) + "/Library"]
        var accepted: [String] = []
        var issues: [ScanIssue] = []
        for raw in rawRoots {
            switch validate(raw, forbiddenSubtrees: forbiddenSubtrees) {
            case .success(let root):
                accepted.append(root)
            case .failure(let message):
                issues.append(ScanIssue(path: raw, reason: .invalidScanRoot, message: message.text))
            }
        }
        return ProjectRootResolution(roots: outermost(accepted), issues: issues)
    }

    /// 复用 `TraversalRootPlanner.minimalRoots` 选出最外层根。
    /// 它返回的是 `standardizingPath` 形式（会去掉 `/private` 前缀），
    /// 这里映射回 realpath 形式，保证与 fts 输出路径、删除 guard 一致。
    private static func outermost(_ roots: [String]) -> [String] {
        let canonicalByStandardized = Dictionary(
            roots.map { (TraversalRootPlanner.normalized($0), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return TraversalRootPlanner.minimalRoots(roots).compactMap { canonicalByStandardized[$0] }
    }

    /// 解析符号链接后的规范路径（fts 以 FTS_PHYSICAL 打开，根本身不能是链接）。
    /// 解析失败时返回标准化后的原路径。
    public static func canonical(_ path: String) -> String {
        let standardized = (path as NSString).standardizingPath
        guard let resolved = realpath(standardized, nil) else { return standardized }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    struct RejectionMessage: Error {
        let text: String
    }

    private static func validate(
        _ raw: String,
        forbiddenSubtrees: [String]
    ) -> Result<String, RejectionMessage> {
        guard raw.hasPrefix("/") else {
            return .failure(RejectionMessage(text: "扫描根必须是绝对路径"))
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: raw, isDirectory: &isDirectory) else {
            return .failure(RejectionMessage(text: "扫描根不存在"))
        }
        guard isDirectory.boolValue else {
            return .failure(RejectionMessage(text: "扫描根不是目录"))
        }
        let root = canonical(raw)
        let standardized = (raw as NSString).standardizingPath
        let forbidden = [root, standardized].contains { path in
            path == "/" || forbiddenSubtrees.contains { TraversalRootPlanner.contains($0, path: path) }
        }
        guard !forbidden else {
            return .failure(RejectionMessage(text: "扫描根不能是系统目录或 ~/Library"))
        }
        return .success(root)
    }
}

/// 项目构建产物扫描根的持久化：
/// `~/Library/Application Support/MacCleaner/project-roots.json`（字符串数组）。
/// 文件不存在或为空数组时使用主目录。
public struct ProjectRootStore: Sendable {
    public let home: String
    public let storePath: String

    public init(home: String = DiskScanner.homeDirectory, storePath: String? = nil) {
        self.home = home
        self.storePath = storePath ?? Self.defaultStorePath(home: home)
    }

    public static func defaultStorePath(home: String) -> String {
        "\(home)/Library/Application Support/MacCleaner/project-roots.json"
    }

    /// 读取原始配置；文件不存在或损坏时返回空数组。
    public func load() -> [String] {
        (try? loadThrowing()) ?? []
    }

    /// 覆盖写入配置（原子写入）。
    public func save(_ roots: [String]) throws {
        let directory = (storePath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        let data = try encoder.encode(roots)
        try data.write(to: URL(fileURLWithPath: storePath), options: .atomic)
    }

    /// 本次扫描生效的根。`overrides` 非 nil（命令行 --project-root）时
    /// 只用于本次运行，不读写配置文件。
    public func effectiveRoots(overrides: [String]? = nil) -> ProjectRootResolution {
        var loadIssues: [ScanIssue] = []
        let raw: [String]
        if let overrides {
            raw = overrides
        } else {
            do {
                raw = try loadThrowing() ?? []
            } catch {
                raw = []
                loadIssues.append(ScanIssue(
                    path: storePath,
                    reason: .readFailed,
                    message: "扫描目录配置无法读取，已改用主目录"
                ))
            }
        }
        guard !raw.isEmpty else {
            return ProjectRootResolution(roots: [ProjectRootValidator.canonical(home)], issues: loadIssues)
        }
        let resolution = ProjectRootValidator.resolve(raw, home: home)
        return ProjectRootResolution(roots: resolution.roots, issues: loadIssues + resolution.issues)
    }

    /// 文件不存在返回 nil；内容无法解析时抛错。
    private func loadThrowing() throws -> [String]? {
        guard FileManager.default.fileExists(atPath: storePath) else { return nil }
        let data = try Data(contentsOf: URL(fileURLWithPath: storePath))
        return try JSONDecoder().decode([String].self, from: data)
    }
}
