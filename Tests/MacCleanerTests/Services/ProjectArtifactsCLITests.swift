import Foundation
import Testing
@testable import MacCleanerCore

/// 项目构建产物命令行集成测试（A1.11、A1.12、A1.20、A1.23）。
/// 全部通过 MAC_CLEANER_HOME 隔离到临时目录，且只使用 --dry-run。
@Suite("Project artifacts CLI")
struct ProjectArtifactsCLITests {
    private static var cliBinary: String {
        FileManager.default.currentDirectoryPath + "/.build/debug/mac-cleaner"
    }

    /// 超过默认 10 MB 阈值的真实数据量。
    private static let artifactBytes = 11 * 1024 * 1024

    private struct CLIResult {
        let status: Int32
        let stdout: String
        let stderr: String
        var output: String { stdout + stderr }
    }

    private func runCLI(
        _ arguments: [String],
        home: String,
        extraEnvironment: [String: String] = [:]
    ) throws -> CLIResult {
        let binary = Self.cliBinary
        guard FileManager.default.fileExists(atPath: binary) else {
            Issue.record("CLI 二进制不存在: \(binary)")
            return CLIResult(status: -1, stdout: "", stderr: "")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["MAC_CLEANER_HOME"] = home
        environment.removeValue(forKey: "ANDROID_HOME")
        environment.removeValue(forKey: "ANDROID_SDK_ROOT")
        environment.merge(extraEnvironment) { _, new in new }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let stdoutData = out.fileHandleForReading.readDataToEndOfFile()
        let stderrData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return CLIResult(
            status: process.terminationStatus,
            stdout: String(decoding: stdoutData, as: UTF8.self),
            stderr: String(decoding: stderrData, as: UTF8.self)
        )
    }

    private func makeStaleNodeProject(_ fx: ProjectArtifactsFixture, _ name: String, daysAgo: Double) throws {
        try fx.makeNodeProject(name, bytes: Self.artifactBytes)
        let date = Date().addingTimeInterval(-daysAgo * 86_400)
        try fx.setActivity(project: name, manifest: "package.json", artifact: "node_modules", date: date)
    }

    /// 跨模块合并后的条目路径为 standardizingPath 形式（/private/var → /var）。
    private func shown(_ fx: ProjectArtifactsFixture, _ relative: String) -> String {
        POSIXFileMetadataProvider.normalized(fx.path(relative))
    }

    /// 摘要中的条目行格式为 "    <路径>  (<大小>)"：用路径加两个空格精确匹配一行。
    private func lists(_ output: String, _ path: String) -> Bool {
        output.contains("    \(path)  ")
    }

    @Test("A1.11 clean --all --yes --dry-run 不包含本模块条目")
    func allExcludesProjectArtifacts() throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try makeStaleNodeProject(fx, "code/old", daysAgo: 30)
        try fx.write("Library/Logs/CLITest/big.log", bytes: 1_300_000)

        let result = try runCLI(["clean", "--all", "--yes", "--dry-run"], home: fx.root)
        #expect(result.status == 0)
        #expect(result.output.contains("扫描 系统日志"))
        #expect(!result.output.contains("项目构建产物"))
        #expect(!result.output.contains(shown(fx, "code/old/node_modules")))
    }

    @Test("A1.12 默认只纳入 7 天前的项目；--stale-days 0 全部；30 全部排除")
    func staleDaysFiltering() throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try makeStaleNodeProject(fx, "code/recent", daysAgo: 3)
        try makeStaleNodeProject(fx, "code/old", daysAgo: 10)
        let recent = shown(fx, "code/recent/node_modules")
        let old = shown(fx, "code/old/node_modules")
        let base = ["clean", "--project-artifacts", "--yes", "--dry-run"]

        let byDefault = try runCLI(base, home: fx.root)
        #expect(byDefault.status == 0)
        #expect(lists(byDefault.output, old))
        #expect(!lists(byDefault.output, recent))

        let all = try runCLI(base + ["--stale-days", "0"], home: fx.root)
        #expect(lists(all.output, old))
        #expect(lists(all.output, recent))

        let none = try runCLI(base + ["--stale-days", "30"], home: fx.root)
        #expect(none.status == 0)
        #expect(!lists(none.output, old))
        #expect(!lists(none.output, recent))
        // dry-run 不删除任何内容
        #expect(fx.exists("code/old/node_modules"))
    }

    @Test("A1.20 --incremental-only 对 Rust 只含 incremental，对 Node 照常")
    func incrementalOnly() throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeCargoProject("code/rs", targetBytes: Self.artifactBytes)
        try fx.write("code/rs/target/debug/incremental/a.bin", bytes: 2 * 1024 * 1024)
        try fx.makeNodeProject("code/web", bytes: Self.artifactBytes)
        // incremental 阈值经测试专用环境变量缩小（只在 MAC_CLEANER_HOME 隔离时生效）
        let env = ["MAC_CLEANER_PROJECT_INCREMENTAL_MIN_SIZE": "\(1024 * 1024)"]
        let args = ["clean", "--project-artifacts", "--stale-days", "0", "--yes", "--dry-run"]

        let result = try runCLI(args + ["--incremental-only"], home: fx.root, extraEnvironment: env)
        #expect(result.status == 0)
        #expect(lists(result.output, shown(fx, "code/rs/target/debug/incremental")))
        #expect(!lists(result.output, shown(fx, "code/rs/target")))
        #expect(lists(result.output, shown(fx, "code/web/node_modules")))

        let whole = try runCLI(args, home: fx.root, extraEnvironment: env)
        #expect(lists(whole.output, shown(fx, "code/rs/target")))
        #expect(!lists(whole.output, shown(fx, "code/rs/target/debug/incremental")))
    }

    @Test("A1.23 scan --project-root 只返回该目录下的命中且不写配置")
    func scanWithProjectRoot() throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        try fx.makeNodeProject("A/p", bytes: Self.artifactBytes)
        try fx.makeNodeProject("B/q", bytes: Self.artifactBytes)

        let result = try runCLI(
            ["scan", "--modules", "project-artifacts", "--project-root", fx.path("B"), "--json"],
            home: fx.root
        )
        #expect(result.status == 0)
        let json = try #require(
            try JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [[String: Any]]
        )
        let module = try #require(json.first { $0["module"] as? String == "project-artifacts" })
        let paths = (module["items"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }
        #expect(paths == [shown(fx, "B/q/node_modules")])
        #expect(module["issues"] is [Any])
        #expect(!FileManager.default.fileExists(atPath: ProjectRootStore(home: fx.root).storePath))
    }

    @Test("A1.22 非法 --project-root 记入 issues 并输出到标准错误")
    func invalidProjectRootReported() throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        let missing = fx.path("missing")
        let result = try runCLI(
            ["scan", "--modules", "project-artifacts", "--project-root", missing, "--json"],
            home: fx.root
        )
        #expect(result.status == 0)
        #expect(result.stderr.contains(missing))
        let json = try #require(
            try JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [[String: Any]]
        )
        let issues = try #require(json.first?["issues"] as? [[String: Any]])
        #expect(issues.compactMap { $0["path"] as? String } == [missing])
    }

    @Test("项目构建产物专属参数必须与 --project-artifacts 一起使用")
    func projectOptionsRequireModuleFlag() throws {
        let fx = try ProjectArtifactsFixture.make()
        defer { fx.remove() }
        let result = try runCLI(["clean", "--all", "--stale-days", "3", "--dry-run"], home: fx.root)
        #expect(result.status != 0)
        #expect(result.output.contains("--project-artifacts"))
    }
}
