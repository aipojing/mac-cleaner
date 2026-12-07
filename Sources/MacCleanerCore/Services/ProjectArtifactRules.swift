import Foundation
import Darwin

/// 一次规则命中：产物目录、生态标签与满足证据的文件路径。
public struct ProjectArtifactMatch: Sendable, Equatable {
    public let artifactPath: String
    public let ecosystem: String
    /// 满足证据的文件（同级清单文件或目录内标记文件）。
    public let evidencePath: String

    public init(artifactPath: String, ecosystem: String, evidencePath: String) {
        self.artifactPath = artifactPath
        self.ecosystem = ecosystem
        self.evidencePath = evidencePath
    }
}

/// 项目构建产物识别规则：“目录名 + 证据”，证据不满足就不算命中。
///
/// 供项目构建产物模块（发现与清理前重新匹配）和大文件模块共用。
/// 规则按声明顺序匹配，第一条满足证据的规则生效：
/// 同一个 `target` 同时满足 cargo 与 maven 时取 cargo。
public enum ProjectArtifactRules {
    /// 证据位置：产物目录同级（项目目录内）或产物目录内部。
    enum Evidence: Sendable {
        case sibling(String)
        case inside(String)
    }

    struct Rule: Sendable {
        let directoryNames: Set<String>
        let evidence: [Evidence]
        let ecosystem: String
    }

    static let rules: [Rule] = [
        Rule(directoryNames: ["target"], evidence: [.sibling("Cargo.toml"), .inside("CACHEDIR.TAG")], ecosystem: "cargo"),
        Rule(directoryNames: ["target"], evidence: [.sibling("pom.xml")], ecosystem: "maven"),
        Rule(directoryNames: ["node_modules"], evidence: [.sibling("package.json")], ecosystem: "node"),
        Rule(directoryNames: [".venv", "venv"], evidence: [.inside("pyvenv.cfg")], ecosystem: "python-venv"),
        Rule(directoryNames: [".next", ".nuxt", ".turbo"], evidence: [.sibling("package.json")], ecosystem: "node"),
        Rule(directoryNames: [".dart_tool"], evidence: [.sibling("pubspec.yaml")], ecosystem: "dart"),
        Rule(directoryNames: ["build"], evidence: [.sibling("pubspec.yaml")], ecosystem: "flutter"),
        Rule(
            directoryNames: ["build"],
            evidence: [.sibling("build.gradle"), .sibling("build.gradle.kts")],
            ecosystem: "gradle"
        ),
        Rule(
            directoryNames: [".gradle"],
            evidence: [
                .sibling("settings.gradle"), .sibling("settings.gradle.kts"),
                .sibling("build.gradle"), .sibling("build.gradle.kts"),
            ],
            ecosystem: "gradle"
        ),
        Rule(directoryNames: ["Pods"], evidence: [.sibling("Podfile")], ecosystem: "cocoapods"),
        Rule(directoryNames: [".build"], evidence: [.sibling("Package.swift")], ecosystem: "swiftpm"),
    ]

    /// 规则表中出现的全部目录名。只有这些名字才需要做证据检查。
    public static let directoryNames: Set<String> = rules.reduce(into: []) { $0.formUnion($1.directoryNames) }

    /// Rust 增量编译缓存的生态标签与子条目标签。
    public static let cargoEcosystem = "cargo"
    public static let incrementalTag = "cargo-incremental"
    public static let subArtifactTag = "sub-artifact"
    static let incrementalDirectoryName = "incremental"

    /// 对一个目录路径执行规则匹配。目录名不在规则表里或证据缺失时返回 nil。
    public static func match(artifactPath: String) -> ProjectArtifactMatch? {
        let name = (artifactPath as NSString).lastPathComponent
        guard directoryNames.contains(name) else { return nil }
        let project = (artifactPath as NSString).deletingLastPathComponent

        for rule in rules where rule.directoryNames.contains(name) {
            for evidence in rule.evidence {
                let candidate: String
                switch evidence {
                case .sibling(let file):
                    candidate = (project as NSString).appendingPathComponent(file)
                case .inside(let file):
                    candidate = (artifactPath as NSString).appendingPathComponent(file)
                }
                if isRegularFile(candidate) {
                    return ProjectArtifactMatch(
                        artifactPath: artifactPath,
                        ecosystem: rule.ecosystem,
                        evidencePath: candidate
                    )
                }
            }
        }
        return nil
    }

    /// `incremental` 子条目路径形状校验：只认
    /// `target/<profile>/incremental` 与 `target/<三元组>/<profile>/incremental`。
    /// 形状符合时返回所属 `target` 路径，否则返回 nil。不检查文件系统。
    public static func incrementalTargetPath(of path: String) -> String? {
        let components = (path as NSString).pathComponents
        guard components.last == incrementalDirectoryName else { return nil }
        for depth in [2, 3] {
            let targetIndex = components.count - 1 - depth
            guard targetIndex >= 1, components[targetIndex] == "target" else { continue }
            return NSString.path(withComponents: Array(components[...targetIndex]))
        }
        return nil
    }

    /// 证据必须是常规文件（跟随符号链接）；同名目录不算证据。
    static func isRegularFile(_ path: String) -> Bool {
        var st = stat()
        guard stat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFREG
    }
}
