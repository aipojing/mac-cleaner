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
        let path = home.path("big.bin")
        let fd = open(path, O_RDWR | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR)
        #expect(fd >= 0)
        // 稀疏文件让读取尽快返回，测的是循环里的取消检查，而不是磁盘排队。
        #expect(ftruncate(fd, 64 * 1024 * 1024) == 0)
        close(fd)

        let task = Task { try await FileHasher().computeFullHash(at: path) }
        task.cancel()
        let clock = ContinuousClock()
        let start = clock.now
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
