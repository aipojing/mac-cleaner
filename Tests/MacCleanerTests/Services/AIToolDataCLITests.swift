import Foundation
import Testing
@testable import MacCleanerCore

/// A6.6 命令行部分：工作产出与会话记录不进入 `clean --ai-caches` 与 `clean --all`。
/// 通过 MAC_CLEANER_HOME 隔离，只执行试运行。
@Suite("AI 工具数据命令行")
struct AIToolDataCLITests {
    private struct CLIResult {
        let status: Int32
        let stdout: String
    }

    private func runCLI(_ arguments: [String], home: String) throws -> CLIResult {
        let binary = FileManager.default.currentDirectoryPath + "/.build/debug/mac-cleaner"
        guard FileManager.default.fileExists(atPath: binary) else {
            Issue.record("CLI 二进制不存在: \(binary)")
            return CLIResult(status: -1, stdout: "")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["MAC_CLEANER_HOME"] = home
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return CLIResult(status: process.terminationStatus, stdout: String(decoding: data, as: UTF8.self))
    }

    private func makeHome() throws -> TemporaryHome {
        let home = try TemporaryHome.fixture()
        try AIToolDataFixture.opsAndSessions(home)
        try AIToolDataFixture.claudeProjects(home)
        try AIToolDataFixture.write(home, ".codex/archived_sessions/rollout-x.jsonl", "{}")
        try AIToolDataFixture.huggingFaceModel(home, name: "org--alpha")
        return home
    }

    @Test("A6.6 clean --ai-caches / --all 的试运行都不包含工作产出与会话记录", arguments: [
        ["clean", "--ai-caches", "--yes", "--dry-run"],
        ["clean", "--all", "--yes", "--dry-run"],
    ])
    func restrictedItemsAreExcluded(arguments: [String]) throws {
        let home = try makeHome()
        defer { home.remove() }

        let result = try runCLI(arguments, home: home.path)

        #expect(result.status == 0)
        // 试运行清单逐条列出路径
        for hidden in [".codex/ops", ".codex/sessions", ".claude/projects", ".codex/archived_sessions"] {
            #expect(!result.stdout.contains(hidden), "输出包含 \(hidden)")
        }
        #expect(result.stdout.contains("models--org--alpha"), "可批量清理的模型缓存应出现在试运行清单里")
        #expect(result.stdout.contains("需在图形界面逐项确认"))
        #expect(FileManager.default.fileExists(atPath: home.path(".codex/ops/handoff-a")))
    }

    @Test("clean --ai-caches --yes --dry-run 不列出任何 dataPaths 条目")
    func yesDryRunOmitsDataPaths() throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let dataPaths = Set(AIToolCachesModule.dataPaths(home: home.path))
        for path in dataPaths {
            let file = (path as NSString).appendingPathComponent("payload.bin")
            try FileManager.default.createDirectory(
                atPath: (file as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true
            )
            try Data("data".utf8).write(to: URL(fileURLWithPath: file))
        }
        let cache = home.path(".codex/cache")
        try AIToolDataFixture.write(home, ".codex/cache/payload.bin", "cache")

        let result = try runCLI(
            ["clean", "--ai-caches", "--yes", "--dry-run"],
            home: home.path
        )

        #expect(result.status == 0)
        #expect(result.stdout.contains(cache))
        for path in dataPaths {
            #expect(!result.stdout.contains(path), "试运行列出了数据目录 \(path)")
        }
    }
}
