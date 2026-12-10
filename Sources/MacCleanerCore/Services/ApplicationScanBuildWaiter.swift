import Foundation

/// 让扫描构建任务的完成结果只交付一次，取消时立即以 `CancellationError` 结束等待。
final class ApplicationScanBuildWaiter<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Result<Value, Error>, Never>?
    private var result: Result<Value, Error>?

    func value(of task: Task<Value, Error>) async throws -> Value {
        Task.detached { [self] in
            complete(await task.result)
        }
        let result = await withCheckedContinuation { continuation in
            install(continuation)
        }
        return try result.get()
    }

    func cancel() {
        complete(.failure(CancellationError()))
    }

    private func install(
        _ continuation: CheckedContinuation<Result<Value, Error>, Never>
    ) {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(returning: result)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    private func complete(_ result: Result<Value, Error>) {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return
        }
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: result)
    }
}
