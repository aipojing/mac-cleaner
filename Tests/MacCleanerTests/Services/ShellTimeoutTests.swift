import Foundation
import Testing
@testable import MacCleanerCore

/// 命令卡住时的超时与取消：超时立即返回，不等待被包装的执行器结束。
@Suite("Shell 命令超时")
struct ShellTimeoutTests {
    @Test("被包装的命令不响应取消时，超时仍按时返回 ShellCommandTimeoutError")
    func timeoutReturnsWithoutWaitingForStuckCommand() async throws {
        let shell = StallingShellExecutor(base: MockShellExecutor(), stalled: ["docker system df"])
        let executor = TimeoutShellExecutor(base: shell, timeout: .milliseconds(200))

        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: ShellCommandTimeoutError.self) {
            _ = try await executor.run("docker", arguments: ["system", "df"])
        }
        #expect(clock.now - start < .seconds(5))
    }

    @Test("命令在时限内完成时原样返回输出")
    func fastCommandReturnsOutput() async throws {
        let mock = MockShellExecutor()
        mock.setResponse(for: "docker version", stdout: "29.4.0")
        let executor = TimeoutShellExecutor(base: mock, timeout: .seconds(5))

        let output = try await executor.run("docker", arguments: ["version"])

        #expect(output.stdout == "29.4.0")
    }

    @Test("命令自身的错误原样传播")
    func commandErrorPropagates() async throws {
        let executor = TimeoutShellExecutor(base: MockShellExecutor(), timeout: .seconds(5))

        await #expect(throws: UnstubbedCommandError.self) {
            _ = try await executor.run("docker", arguments: ["info"])
        }
    }

    @Test("超时错误说明含命令与秒数")
    func timeoutErrorDescribesCommand() {
        let error = ShellCommandTimeoutError(command: "docker system df", timeout: .seconds(15))
        #expect(error.description.contains("docker system df"))
        #expect(error.description.contains("15"))
    }

    @Test("真实进程：超时后终止子进程并按时返回")
    func processRunnerIsTerminatedOnTimeout() async throws {
        let marker = "mc-timeout-\(UUID().uuidString)"
        let executor = TimeoutShellExecutor(base: ProcessRunner(), timeout: .milliseconds(300))

        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: ShellCommandTimeoutError.self) {
            _ = try await executor.run("sh", arguments: ["-c", "sleep 30; echo \(marker)"])
        }
        #expect(clock.now - start < .seconds(5))
        try await Task.sleep(for: .milliseconds(500))
        #expect(!(try Self.processListContains(marker)), "超时后子进程仍在运行")
    }

    @Test("真实进程：任务取消时终止子进程并抛出 CancellationError")
    func processRunnerHonorsCancellation() async throws {
        let marker = "mc-cancel-\(UUID().uuidString)"
        let task = Task {
            try await ProcessRunner().run("sh", arguments: ["-c", "sleep 30; echo \(marker)"])
        }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()

        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(clock.now - start < .seconds(5))
        try await Task.sleep(for: .milliseconds(500))
        #expect(!(try Self.processListContains(marker)), "取消后子进程仍在运行")
    }

    @Test("真实进程：启动前已取消时不启动进程")
    func processRunnerDoesNotLaunchWhenAlreadyCancelled() async throws {
        let marker = "mc-precancel-\(UUID().uuidString)"
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ProcessRunner().run("sh", arguments: ["-c", "sleep 30; echo \(marker)"])
        }

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(!(try Self.processListContains(marker)))
    }

    /// 只读查询进程列表（`ps`），判断带标记的命令是否仍在运行。
    private static func processListContains(_ marker: String) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "command"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .contains { $0.contains(marker) && !$0.contains("/bin/ps") }
    }
}

/// 让指定命令“卡住”的执行器：不响应取消，最多睡 30 秒，模拟 docker daemon 无响应。
/// 其余命令转交 `MockShellExecutor`。
final class StallingShellExecutor: ShellExecutor, @unchecked Sendable {
    private let base: MockShellExecutor
    private let stalled: Set<String>
    private let lock = NSLock()
    private var stalledCalls: [String] = []

    init(base: MockShellExecutor, stalled: Set<String>) {
        self.base = base
        self.stalled = stalled
    }

    var stalledCommands: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stalledCalls
    }

    func run(_ command: String, arguments: [String]) async throws -> ShellOutput {
        let key = ([command] + arguments).joined(separator: " ")
        guard stalled.contains(key) else {
            return try await base.run(command, arguments: arguments)
        }
        lock.lock()
        stalledCalls.append(key)
        lock.unlock()
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        return ShellOutput(stdout: "", stderr: "", exitCode: 0)
    }
}
