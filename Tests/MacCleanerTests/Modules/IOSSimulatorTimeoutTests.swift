import Foundation
import Testing
@testable import MacCleanerCore

@Suite("iOS 模拟器扫描时限")
struct IOSSimulatorTimeoutTests {
    @Test("默认扫描时限为 15 秒")
    func defaultScanTimeoutIsFifteenSeconds() {
        #expect(IOSSimulatorsModule.defaultScanCommandTimeout == .seconds(15))
    }

    @Test("list 命令超时后扫描仍返回，并保留另一条列表的结果")
    func timedOutListKeepsTheOtherResult() async throws {
        let shell = TimeoutDevicesShell()
        let module = IOSSimulatorsModule(shell: shell, scanCommandTimeout: .milliseconds(200))

        let result = try await module.scan(context: ScanContext())

        #expect(result.issues.contains { $0.reason == .timedOut && $0.path.contains("list devices") })
        #expect(result.items.contains { $0.subcategory == "runtime:com.apple.CoreSimulator.SimRuntime.iOS-18-0" })
    }

    @Test("设备列表与 runtime 列表并行执行")
    func deviceAndRuntimeListsOverlap() async throws {
        let shell = OverlapListShell()
        let module = IOSSimulatorsModule(shell: shell, scanCommandTimeout: .seconds(15))

        _ = try await module.scan(context: ScanContext())

        #expect(shell.maxInFlight >= 2)
    }

    @Test("删除命令不经过扫描时限")
    func deleteIsNotBoundByScanTimeout() async throws {
        let mock = MockShellExecutor()
        mock.setResponses(for: "xcrun simctl list devices -j", [
            ShellOutput(
                stdout: "{\"devices\":{\"runtime\":[{\"udid\":\"AAA-111\"}]}}",
                stderr: "",
                exitCode: 0
            ),
            ShellOutput(stdout: "{\"devices\":{\"runtime\":[]}}", stderr: "", exitCode: 0),
        ])
        mock.setResponse(for: "xcrun simctl delete AAA-111")
        let shell = SlowDeleteShell(base: mock, delay: .milliseconds(400))
        let module = IOSSimulatorsModule(shell: shell, scanCommandTimeout: .milliseconds(100))
        let item = CleanableItem(
            path: "/tmp/simulators",
            displayName: "设备",
            size: 100,
            category: .iosSimulators,
            subcategory: "devices:v2:AAA-111=100"
        )

        let clock = ContinuousClock()
        let start = clock.now
        let report = try await module.clean(items: [item], dryRun: false)

        #expect(clock.now - start >= .milliseconds(400))
        #expect(report.successCount == 1)
        #expect(report.failureCount == 0)
        #expect(mock.executedCommands.contains { $0.arguments == ["simctl", "delete", "AAA-111"] })
    }
}

private final class TimeoutDevicesShell: ShellExecutor, @unchecked Sendable {
    func run(_ command: String, arguments: [String]) async throws -> ShellOutput {
        if arguments == ["simctl", "list", "devices", "-j"] {
            throw ShellCommandTimeoutError(
                command: "xcrun simctl list devices -j",
                timeout: .seconds(15)
            )
        }
        if arguments == ["simctl", "runtime", "list", "-j"] {
            let json = """
            [{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-18-0","version":"18.0","sizeBytes":1000,"platform":"iOS"}]
            """
            return ShellOutput(stdout: json, stderr: "", exitCode: 0)
        }
        return ShellOutput(stdout: "{\"runtimes\":[]}", stderr: "", exitCode: 0)
    }
}

private final class OverlapListShell: ShellExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight = 0
    private var _maxInFlight = 0

    var maxInFlight: Int {
        lock.lock()
        defer { lock.unlock() }
        return _maxInFlight
    }

    func run(_ command: String, arguments: [String]) async throws -> ShellOutput {
        noteStarted()
        try await Task.sleep(for: .milliseconds(80))
        noteFinished()

        if arguments == ["simctl", "list", "devices", "-j"] {
            return ShellOutput(stdout: "{\"devices\":{}}", stderr: "", exitCode: 0)
        }
        if arguments == ["simctl", "runtime", "list", "-j"] {
            return ShellOutput(stdout: "[]", stderr: "", exitCode: 0)
        }
        return ShellOutput(stdout: "{\"runtimes\":[]}", stderr: "", exitCode: 0)
    }

    private func noteStarted() {
        lock.lock()
        inFlight += 1
        _maxInFlight = max(_maxInFlight, inFlight)
        lock.unlock()
    }

    private func noteFinished() {
        lock.lock()
        inFlight -= 1
        lock.unlock()
    }
}

private final class SlowDeleteShell: ShellExecutor, @unchecked Sendable {
    let base: MockShellExecutor
    let delay: Duration

    init(base: MockShellExecutor, delay: Duration) {
        self.base = base
        self.delay = delay
    }

    func run(_ command: String, arguments: [String]) async throws -> ShellOutput {
        if arguments.contains("delete") {
            try await Task.sleep(for: delay)
        }
        return try await base.run(command, arguments: arguments)
    }
}
