import Foundation

public struct ProcessRunner: ShellExecutor {
    public init() {}

    public func run(_ command: String, arguments: [String] = []) async throws -> ShellOutput {
        let process = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()

        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [command] + arguments
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        // 输出收集：进程退出后 pipe 必然 EOF。两条管道各自在并发队列上
        // 同步读到 EOF（避免单边读造成的 buffer 死锁）。
        // 不使用 readabilityHandler——terminationHandler 与 handler 回调
        // 之间存在「已读取未 append」的尾部丢失竞态。
        // 不使用 waitUntilExit——它在当前线程跑 run loop 等跨线程唤醒，
        // 在 GCD 工作线程上并发使用会偶发永久挂起（子进程已退出仍不返回）。
        // 改为：两路读到 EOF + terminationHandler 触发，三者都完成后才 resume。
        //
        // 取消：终止子进程（必要时 SIGKILL）并立即抛出 CancellationError，
        // 不等待管道 EOF（孙进程可能继续持有管道）。
        let state = ResumeState(process: process)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard state.install(continuation) else { return }
                let collected = CollectedOutput()
                let queue = DispatchQueue(label: "maccleaner.processrunner", attributes: .concurrent)
                let group = DispatchGroup()

                group.enter()
                queue.async {
                    let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    collected.setStdout(data)
                    group.leave()
                }
                group.enter()
                queue.async {
                    let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    collected.setStderr(data)
                    group.leave()
                }
                // 必须在 run() 之前设置，避免进程过快退出时错过回调。
                group.enter()
                process.terminationHandler = { _ in group.leave() }
                group.notify(queue: queue) {
                    state.resume(ShellOutput(
                        stdout: String(data: collected.stdout, encoding: .utf8) ?? "",
                        stderr: String(data: collected.stderr, encoding: .utf8) ?? "",
                        exitCode: process.terminationStatus
                    ))
                }

                do {
                    try state.launch()
                } catch {
                    // 未启动（启动失败或已取消）：关掉写端让读侧 EOF，收集队列随后退出。
                    // terminationHandler 不会触发，notify 永不执行；此处是唯一 resume。
                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForWriting.close()
                    state.resume(throwing: error)
                }
            }
        } onCancel: {
            state.cancel()
        }
    }
}

/// 保证 continuation 恰好 resume 一次，并协调启动与取消：
/// 取消早于启动时不启动进程；晚于启动时终止进程。
private final class ResumeState: @unchecked Sendable {
    /// SIGTERM 后仍未退出时补发 SIGKILL 的等待时间。
    private static let killGrace: DispatchTimeInterval = .seconds(2)

    private let lock = NSLock()
    private let process: Process
    private var continuation: CheckedContinuation<ShellOutput, any Error>?
    private var launched = false
    private var cancelled = false

    init(process: Process) {
        self.process = process
    }

    /// 安装 continuation；已取消时立即抛出 CancellationError 并返回 false。
    func install(_ continuation: CheckedContinuation<ShellOutput, any Error>) -> Bool {
        lock.lock()
        guard !cancelled else {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    /// 在锁内启动进程：与 `cancel()` 互斥，二者只会有一种先后顺序。
    func launch() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { throw CancellationError() }
        try process.run()
        launched = true
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let shouldTerminate = launched
        let pending = continuation
        continuation = nil
        lock.unlock()
        if shouldTerminate { terminate() }
        pending?.resume(throwing: CancellationError())
    }

    private func terminate() {
        let process = process
        guard process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.killGrace) {
            if process.isRunning { kill(pid, SIGKILL) }
        }
    }

    func resume(_ output: ShellOutput) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: output)
    }

    func resume(throwing error: any Error) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(throwing: error)
    }
}

/// 两条管道读取结果的锁保护容器。
private final class CollectedOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var stdoutData = Data()
    private var stderrData = Data()

    var stdout: Data {
        lock.lock()
        defer { lock.unlock() }
        return stdoutData
    }

    var stderr: Data {
        lock.lock()
        defer { lock.unlock() }
        return stderrData
    }

    func setStdout(_ data: Data) {
        lock.lock()
        stdoutData = data
        lock.unlock()
    }

    func setStderr(_ data: Data) {
        lock.lock()
        stderrData = data
        lock.unlock()
    }
}
