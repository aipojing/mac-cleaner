import Foundation

/// 命令在时限内未完成。
public struct ShellCommandTimeoutError: Error, Equatable, Sendable, CustomStringConvertible {
    public let command: String
    public let timeout: Duration

    public init(command: String, timeout: Duration) {
        self.command = command
        self.timeout = timeout
    }

    public var description: String {
        "命令在 \(Self.seconds(timeout)) 秒内未完成：\(command)"
    }

    static func seconds(_ duration: Duration) -> String {
        let components = duration.components
        let value = Double(components.seconds) + Double(components.attoseconds) / 1e18
        return value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
    }
}

/// 给任意 `ShellExecutor` 加时限：超时立即抛出 `ShellCommandTimeoutError`，
/// 并取消被包装的调用（`ProcessRunner` 会据此终止子进程）。
///
/// 不等待被包装的调用结束：即使它不响应取消（例如子进程持有管道不退出），
/// 调用方也按时返回。只用于只读的扫描类命令；清理类命令不要套短时限。
public struct TimeoutShellExecutor: ShellExecutor {
    private let base: any ShellExecutor
    private let timeout: Duration

    public init(base: any ShellExecutor, timeout: Duration) {
        self.base = base
        self.timeout = timeout
    }

    public func run(_ command: String, arguments: [String]) async throws -> ShellOutput {
        let race = TimeoutRace()
        let base = base
        let timeoutError = ShellCommandTimeoutError(
            command: ([command] + arguments).joined(separator: " "),
            timeout: timeout
        )
        let timeout = timeout
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.install(continuation)
                race.start(
                    work: Task {
                        do {
                            race.finish(.success(try await base.run(command, arguments: arguments)))
                        } catch {
                            race.finish(.failure(error))
                        }
                    },
                    timer: Task {
                        try? await Task.sleep(for: timeout)
                        guard !Task.isCancelled else { return }
                        race.finish(.failure(timeoutError))
                    }
                )
            }
        } onCancel: {
            race.finish(.failure(CancellationError()))
        }
    }
}

/// 命令与计时器的竞争：先完成者恰好 resume 一次，并取消另一方。
private final class TimeoutRace: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<ShellOutput, any Error>?
    private var pendingResult: Result<ShellOutput, any Error>?
    private var finished = false
    private var tasks: [Task<Void, Never>] = []

    /// 安装 continuation；若已有结果（例如取消早于安装）立即 resume。
    func install(_ continuation: CheckedContinuation<ShellOutput, any Error>) {
        lock.lock()
        guard let result = pendingResult else {
            self.continuation = continuation
            lock.unlock()
            return
        }
        pendingResult = nil
        lock.unlock()
        continuation.resume(with: result)
    }

    func start(work: Task<Void, Never>, timer: Task<Void, Never>) {
        lock.lock()
        let alreadyFinished = finished
        if !alreadyFinished { tasks = [work, timer] }
        lock.unlock()
        if alreadyFinished {
            work.cancel()
            timer.cancel()
        }
    }

    func finish(_ result: Result<ShellOutput, any Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let pending = continuation
        continuation = nil
        if pending == nil { pendingResult = result }
        let running = tasks
        tasks = []
        lock.unlock()
        running.forEach { $0.cancel() }
        pending?.resume(with: result)
    }
}
