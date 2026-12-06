import Foundation
import Testing

/// 开发者缓存扫描问题的命令行输出（A3.7）。通过 MAC_CLEANER_HOME 隔离，只执行只读扫描。
@Suite("Developer caches CLI issues")
struct DeveloperCachesCLITests {
    private static var cliBinary: String {
        FileManager.default.currentDirectoryPath + "/.build/debug/mac-cleaner"
    }

    private struct CLIResult {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    private func runCLI(_ arguments: [String], home: String) throws -> CLIResult {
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

    @Test("A3.7 scan --json 每个模块都有 issues 数组；无读权限目录写入 issues 并输出到标准错误")
    func scanJSONListsIssuesAndStderr() throws {
        let home = try TemporaryHome.fixture(files: [
            ".npm/a.bin": "npm",
            ".cargo/registry/cache/b.bin": "cargo",
            "Library/Developer/Xcode/DerivedData/App-abc/c.bin": "dd",
        ])
        defer { home.remove() }
        let npm = home.path(".npm")
        chmod(npm, 0o000)
        defer { chmod(npm, 0o755) }

        let result = try runCLI(["scan", "--modules", "dev-caches,xcode", "--json"], home: home.path)

        #expect(result.status == 0)
        #expect(result.stderr.contains(npm))
        let json = try #require(
            try JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [[String: Any]]
        )
        #expect(Set(json.compactMap { $0["module"] as? String }) == ["dev-caches", "xcode"])
        for module in json {
            #expect(module["issues"] is [Any], "\(module["module"] ?? "?") 缺少 issues 数组")
        }
        let devCaches = try #require(json.first { $0["module"] as? String == "dev-caches" })
        let issues = try #require(devCaches["issues"] as? [[String: Any]])
        #expect(issues.compactMap { $0["path"] as? String } == [npm])
        #expect(issues.first?["reason"] as? String == "permission-denied")
        let paths = (devCaches["items"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }
        #expect(paths == [home.path(".cargo/registry/cache")])
    }
}
