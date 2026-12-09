import Foundation
import Testing
@testable import MacCleanerCore

@Suite("低空间通知")
struct LowSpaceEpisodeTests {
    @Test("阈值 20% 时可用 15% 算低空间")
    func fifteenPercentIsLowAtTwenty() {
        #expect(LowSpacePolicy.isLow(freePercent: 15, thresholdPercent: 20))
        #expect(!LowSpacePolicy.isLow(freePercent: 20, thresholdPercent: 20))
    }

    @Test("同一次低空间只通知一次，恢复后再次跌破才通知第二次")
    func episodeNotifiesOnceUntilRecovery() {
        var episode = LowSpaceEpisode()
        let decisions = [true, true, true, false, true].map { episode.observe(isLow: $0) }
        #expect(decisions == [true, false, false, false, true])
    }

    @Test("24 小时内的后台结果可以直接打开")
    func freshCachedScanDoesNotNeedRescan() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let recent = now.addingTimeInterval(-23 * 60 * 60)
        let old = now.addingTimeInterval(-(24 * 60 * 60 + 1))
        #expect(CachedScanFreshness.decide(lastScanDate: recent, now: now) == .fresh)
        #expect(CachedScanFreshness.decide(lastScanDate: old, now: now) == .stale)
        #expect(CachedScanFreshness.decide(lastScanDate: nil, now: now) == .stale)
    }
}
