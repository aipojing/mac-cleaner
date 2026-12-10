import Darwin
import Foundation
import Testing
@testable import MacCleanerCore

@Suite("全量哈希可取消")
struct FileHasherCancellationTests {
    @Test("取消后 1 秒内抛出 CancellationError")
    func cancellationStopsWithinOneSecond() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let path = home.path("big.fifo")
        try #require(mkfifo(path, S_IRUSR | S_IWUSR) == 0)

        let task = Task { try await FileHasher().computeFullHash(at: path) }
        let rendezvous = FifoWriterRendezvous()
        let writeFD = await rendezvous.open(fifo: path)
        try #require(writeFD >= 0)
        task.cancel()
        let clock = ContinuousClock()
        let start = clock.now
        var byte: UInt8 = 1
        _ = Darwin.write(writeFD, &byte, 1)
        close(writeFD)
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(clock.now - start < .seconds(1))
    }

    @Test("异步全量哈希与同步结果一致")
    func matchesSynchronousFullHash() async throws {
        let home = try TemporaryHome.fixture(files: ["small.bin": "hello-hash"])
        defer { home.remove() }
        let path = home.path("small.bin")
        let hasher = FileHasher()
        let asyncHash = try await hasher.computeFullHash(at: path)
        #expect(asyncHash == hasher.fullHash(at: path))
    }
}

/// 在后台打开 fifo 的写端。打开成功说明读端已经进入 `open`，计时从这之后开始。
private final class FifoWriterRendezvous: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Int32, Never>?
    private var fd: Int32 = -1

    func open(fifo: String) async -> Int32 {
        await withCheckedContinuation { continuation in
            begin(continuation, fifo: fifo)
        }
    }

    private func begin(_ continuation: CheckedContinuation<Int32, Never>, fifo: String) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
        DispatchQueue.global(qos: .userInitiated).async {
            let fd = Darwin.open(fifo, O_WRONLY)
            self.finish(fd)
        }
    }

    private func finish(_ fd: Int32) {
        lock.lock()
        let continuation = self.continuation
        self.fd = fd
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: fd)
    }
}
