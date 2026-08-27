import Foundation
import MacCleanerCore

/// 未打桩命令错误：默认失败，防止测试隐式依赖“未匹配也成功”的假象。
struct UnstubbedCommandError: Error, CustomStringConvertible {
    let command: String
    var description: String { "MockShellExecutor: unstubbed command '\(command)'" }
}

final class MockShellExecutor: ShellExecutor, @unchecked Sendable {
    private struct ResponseQueue {
        let outputs: [ShellOutput]
        var nextIndex = 0

        mutating func next() -> ShellOutput? {
            guard nextIndex < outputs.count else { return nil }
            defer { nextIndex += 1 }
            return outputs[nextIndex]
        }
    }

    private struct State {
        var responses: [String: ShellOutput] = [:]
        var responseQueues: [String: ResponseQueue] = [:]
        var executedCommands: [(command: String, arguments: [String])] = []
        var unmatchedCommands: [String] = []
    }

    private let lock = NSLock()
    private var state = State()

    var executedCommands: [(command: String, arguments: [String])] {
        withLock { $0.executedCommands }
    }

    /// 未命中 responses 的调用（每次都会抛 UnstubbedCommandError）；
    /// 测试可断言“没有意外的 shell 调用”。
    var unmatchedCommands: [String] {
        withLock { $0.unmatchedCommands }
    }

    func run(_ command: String, arguments: [String]) async throws -> ShellOutput {
        let key = ([command] + arguments).joined(separator: " ")
        let result: Result<ShellOutput, UnstubbedCommandError> = withLock { state in
            state.executedCommands.append((command, arguments))
            if var queue = state.responseQueues[key], let response = queue.next() {
                state.responseQueues[key] = queue
                return .success(response)
            }
            if let response = state.responses[key] {
                return .success(response)
            }
            state.unmatchedCommands.append(key)
            return .failure(UnstubbedCommandError(command: key))
        }
        return try result.get()
    }

    func setResponse(for command: String, stdout: String = "", stderr: String = "", exitCode: Int32 = 0) {
        withLock { state in
            state.responseQueues.removeValue(forKey: command)
            state.responses[command] = ShellOutput(stdout: stdout, stderr: stderr, exitCode: exitCode)
        }
    }

    func setResponses(for command: String, _ outputs: [ShellOutput]) {
        withLock { state in
            state.responses.removeValue(forKey: command)
            state.responseQueues[command] = ResponseQueue(outputs: outputs)
        }
    }

    private func withLock<T>(_ body: (inout State) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&state)
    }
}
