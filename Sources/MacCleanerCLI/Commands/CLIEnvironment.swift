import Foundation
import MacCleanerCore

/// 命令行运行环境：隔离主目录（集成测试）与扫描问题输出。
enum CLIEnvironment {
    /// `MAC_CLEANER_HOME` 指向的替代主目录（必须是绝对路径），用于隔离运行。
    static var isolatedHome: URL? {
        ProcessInfo.processInfo.environment["MAC_CLEANER_HOME"].flatMap { path in
            guard path.hasPrefix("/") else { return nil }
            return URL(fileURLWithPath: path).standardizedFileURL
        }
    }

    /// Rust incremental 子条目阈值。测试专用的
    /// `MAC_CLEANER_PROJECT_INCREMENTAL_MIN_SIZE` 只在隔离运行时生效，
    /// 避免集成测试为达到 1 GB 阈值写入真实数据。
    static var projectIncrementalMinimumSize: Int64 {
        guard isolatedHome != nil,
              let raw = ProcessInfo.processInfo.environment["MAC_CLEANER_PROJECT_INCREMENTAL_MIN_SIZE"],
              let value = Int64(raw), value > 0
        else { return ProjectArtifactsModule.defaultMinimumIncrementalSize }
        return value
    }

    /// 把各模块的扫描问题逐条写到标准错误。
    static func printIssues(_ results: [ScanResult]) {
        let lines = results.flatMap { result in
            result.issues.map { issue in
                "⚠ \(result.module.displayName): \(issue.path) — \(issue.message)"
            }
        }
        guard !lines.isEmpty else { return }
        let text = (["", "以下位置未能读取或已被忽略:"] + lines).joined(separator: "\n") + "\n"
        FileHandle.standardError.write(Data(text.utf8))
    }

    /// `--project-root` 为空时返回 nil（使用配置或主目录）。
    static func projectRoots(_ values: [String]) -> [String]? {
        values.isEmpty ? nil : values
    }
}
