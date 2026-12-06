import Foundation
import Testing
@testable import MacCleanerCore

/// ProcessRunner 并发压力回归测试。
///
/// 旧实现在 GCD 工作线程上调用 `waitUntilExit()`，并发大量短命子进程时
/// 偶发永久挂起（子进程已退出但等待不返回）。这里用整体超时把“挂起”
/// 转换成可断言的失败，而不是让整个测试进程卡死。
@Suite("ProcessRunner concurrency stress")
struct ProcessRunnerStressTests {
    private static let totalRuns = 400
    private static let maxInFlight = 32
    private static let timeoutSeconds: Double = 60

    @Test("并发启动数百个短命进程全部在超时内完成，输出与退出码正确")
    func manyConcurrentShortLivedProcesses() async throws {
        let outcome = await Self.runWithTimeout(seconds: Self.timeoutSeconds) {
            try await Self.runStressBatch()
        }
        switch outcome {
        case .timedOut:
            Issue.record("ProcessRunner 在 \(Int(Self.timeoutSeconds)) 秒内未完成全部 \(Self.totalRuns) 次运行（疑似挂起）")
        case .failed(let error):
            Issue.record("ProcessRunner 运行出错: \(error)")
        case .finished(let failures):
            #expect(failures.isEmpty, "输出或退出码不符: \(failures.prefix(5))")
        }
    }

    /// 交替运行 `/usr/bin/true`（无输出）与带 stdout/stderr 输出的命令。
    private static func runStressBatch() async throws -> [String] {
        let runner = ProcessRunner()
        return try await withThrowingTaskGroup(of: String?.self) { group in
            var failures: [String] = []
            var launched = 0
            func launch(_ index: Int) {
                group.addTask { try await check(runner: runner, index: index) }
            }
            while launched < min(maxInFlight, totalRuns) {
                launch(launched)
                launched += 1
            }
            while let result = try await group.next() {
                if let failure = result { failures.append(failure) }
                if launched < totalRuns {
                    launch(launched)
                    launched += 1
                }
            }
            return failures
        }
    }

    private static func check(runner: ProcessRunner, index: Int) async throws -> String? {
        if index.isMultiple(of: 2) {
            let output = try await runner.run("true", arguments: [])
            return output.exitCode == 0 && output.stdout.isEmpty ? nil : "true#\(index): \(output.exitCode)"
        }
        let output = try await runner.run("sh", arguments: ["-c", "echo out\(index); echo err\(index) >&2; exit 3"])
        let ok = output.exitCode == 3
            && output.stdout == "out\(index)\n"
            && output.stderr == "err\(index)\n"
        return ok ? nil : "sh#\(index): code=\(output.exitCode) out=\(output.stdout) err=\(output.stderr)"
    }

    private enum Outcome: Sendable {
        case finished([String])
        case failed(String)
        case timedOut
    }

    /// 与超时竞争；挂起的工作任务被放弃（无法取消阻塞中的 continuation），
    /// 测试仍能以失败结束而不是卡死整个测试进程。
    private static func runWithTimeout(
        seconds: Double,
        _ work: @escaping @Sendable () async throws -> [String]
    ) async -> Outcome {
        await withCheckedContinuation { (continuation: CheckedContinuation<Outcome, Never>) in
            let gate = OnceGate(continuation)
            Task.detached {
                do {
                    gate.finish(.finished(try await work()))
                } catch {
                    gate.finish(.failed(String(describing: error)))
                }
            }
            Task.detached {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                gate.finish(.timedOut)
            }
        }
    }

    private final class OnceGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Outcome, Never>?

        init(_ continuation: CheckedContinuation<Outcome, Never>) {
            self.continuation = continuation
        }

        func finish(_ outcome: Outcome) {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume(returning: outcome)
        }
    }
}
