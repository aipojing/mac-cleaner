import Foundation
import Testing
@testable import MacCleanerCore

/// 统计抽样和全量哈希次数。锁只在同步方法里使用。
final class CountingContentHasher: DuplicateContentHashing, FileHashComputing, @unchecked Sendable {
    private let lock = NSLock()
    private let inner = FileHasher()
    private var samples = 0
    private var fulls = 0

    var sampleCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return samples
    }

    var fullCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return fulls
    }

    func sampledHash(path: String, logicalSize: Int64, chunkSize: Int64) -> String? {
        noteSample()
        return inner.sampledHash(path: path, logicalSize: logicalSize, chunkSize: chunkSize)
    }

    func computeFullHash(at path: String) async throws -> String {
        noteFull()
        return try await inner.computeFullHash(at: path)
    }

    private func noteSample() {
        lock.lock()
        samples += 1
        lock.unlock()
    }

    private func noteFull() {
        lock.lock()
        fulls += 1
        lock.unlock()
    }
}

@Suite("小文件只读一次")
struct DuplicateSmallFileHashTests {
    @Test("一组小文件每个只被抽样读取一次，不写持久缓存")
    func smallFilesAreReadOnce() async throws {
        let directory = NSTemporaryDirectory() + "dup-once-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let payload = Data(repeating: 0x41, count: 32)
        for name in ["a.bin", "b.bin", "c.bin"] {
            try payload.write(to: URL(fileURLWithPath: "\(directory)/\(name)"))
        }

        let hasher = CountingContentHasher()
        let storage = CountingHashStore()
        let cache = FileHashCache(hasher: hasher, storage: storage)
        let module = DuplicateFilesModule(
            scanRoot: directory,
            minSize: 1,
            hasher: hasher,
            hashCache: cache,
            traversalExecutor: .shared
        )
        let result = try await module.scan(context: ScanContext())

        #expect(result.items.count == 3)
        #expect(hasher.sampleCalls == 3)
        #expect(hasher.fullCalls == 0)
        #expect(storage.writes == 0)
    }
}
