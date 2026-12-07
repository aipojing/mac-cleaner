import Foundation
import Testing

/// `scan` 子命令的表格输出与参数校验。通过 MAC_CLEANER_HOME 隔离，只执行只读扫描。
@Suite("scan 命令行")
struct ScanCommandCLITests {
    private struct CLIResult {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    private func runCLI(_ arguments: [String], home: String) throws -> CLIResult {
        let binary = FileManager.default.currentDirectoryPath + "/.build/debug/mac-cleaner"
        guard FileManager.default.fileExists(atPath: binary) else {
            Issue.record("CLI 二进制不存在: \(binary)")
            return CLIResult(status: -1, stdout: "", stderr: "")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["MAC_CLEANER_HOME"] = home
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

    @Test("不带 --json 时输出模块表格与全部候选合计")
    func tableOutputListsModules() throws {
        let home = try TemporaryHome.fixture(files: [".codex/ops/handoff/report.md": "work"])
        defer { home.remove() }

        let result = try runCLI(["scan", "--modules", "ai-caches"], home: home.path)

        #expect(result.status == 0)
        #expect(result.stdout.contains("开始扫描"))
        #expect(result.stdout.contains("AI 工具缓存"))
        #expect(result.stdout.contains("全部候选"))
    }

    @Test("未识别的模块名报错并列出可用模块")
    func unknownModuleIsRejected() throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }

        let result = try runCLI(["scan", "--modules", "no-such-module"], home: home.path)

        #expect(result.status != 0)
        #expect(result.stderr.contains("未识别的模块"))
        #expect(result.stderr.contains("ai-caches"))
    }

    @Test("--project-root 只能与 project-artifacts 一起使用")
    func projectRootRequiresProjectArtifacts() throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }

        let result = try runCLI(["scan", "--modules", "ai-caches", "--project-root", home.path], home: home.path)

        #expect(result.status != 0)
        #expect(result.stderr.contains("--project-root"))
    }

    @Test("没有可用模块时给出提示")
    func noAvailableModules() throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }

        // 隔离运行不注册系统级的模拟器模块
        let result = try runCLI(["scan", "--modules", "simulators"], home: home.path)

        #expect(result.status == 0)
        #expect(result.stdout.contains("没有可用的清理模块"))
    }
}
