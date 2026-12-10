import Foundation
import Testing
@testable import MacCleanerCore

@Suite("重复文件扫描性能")
struct DuplicateScanPerformanceTests {
    /// 默认不进 `swift test`。它和候选合并基准抢 CPU 时，后者会越过 0.5 秒。
    /// 单独跑：`MAC_CLEANER_BENCH=1 swift test --filter DuplicateScanPerformanceTests`
    @Test(
        "5000 对小文件的扫描耗时",
        .enabled(if: ProcessInfo.processInfo.environment["MAC_CLEANER_BENCH"] == "1")
    )
    func scansFiveThousandSmallPairs() async throws {
        let directory = NSTemporaryDirectory() + "dup-perf-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }

        for index in 0..<5_000 {
            var bytes = Data(count: 32)
            bytes[0] = UInt8(index & 0xFF)
            bytes[1] = UInt8((index >> 8) & 0xFF)
            bytes[2] = 0xD1
            try bytes.write(to: URL(fileURLWithPath: "\(directory)/a-\(index).bin"))
            try bytes.write(to: URL(fileURLWithPath: "\(directory)/b-\(index).bin"))
        }

        let module = DuplicateFilesModule(scanRoot: directory, minSize: 1)
        let clock = ContinuousClock()
        let start = clock.now
        let result = try await module.scan(context: ScanContext())
        let elapsed = clock.now - start
        #expect(result.items.count == 10_000)
        // 改动前同机扫描 1.617 秒。一半是 0.809 秒。
        #expect(elapsed < .milliseconds(809))
    }
}
