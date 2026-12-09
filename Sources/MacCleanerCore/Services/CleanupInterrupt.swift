import Foundation

/// 清理过程中的协作中断。当前条目由执行器完成或回滚，之后的条目不再开始。
public final class CleanupInterrupt: @unchecked Sendable {
    public static let shared = CleanupInterrupt()

    private let lock = NSLock()
    private var interrupted = false

    public var isInterrupted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return interrupted
    }

    public func interrupt() {
        lock.lock()
        interrupted = true
        lock.unlock()
    }

    public func reset() {
        lock.lock()
        interrupted = false
        lock.unlock()
    }
}
