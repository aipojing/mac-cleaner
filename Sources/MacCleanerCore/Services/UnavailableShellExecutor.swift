import Foundation

/// 隔离运行时使用的执行器：任何命令都按“不可用”处理，不启动外部进程。
///
/// 模块以替代主目录构造（例如 `MAC_CLEANER_HOME` 集成测试）时，真实命令
/// 读取的是真实主目录的环境（如 `go env GOMODCACHE`），会破坏隔离。
public struct UnavailableShellExecutor: ShellExecutor {
    public struct CommandUnavailableError: Error, Equatable, Sendable {
        public let command: String
    }

    public init() {}

    public func run(_ command: String, arguments: [String]) async throws -> ShellOutput {
        throw CommandUnavailableError(command: ([command] + arguments).joined(separator: " "))
    }
}
