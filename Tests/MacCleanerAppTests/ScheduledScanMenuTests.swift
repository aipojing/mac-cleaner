import Foundation
import Testing
import MacCleanerCore
@testable import DevClean

@MainActor
@Suite("定时扫描的菜单栏入口")
struct ScheduledScanMenuTests {
    @Test("阈值 20% 时可用 15% 在菜单栏算低空间")
    func configuredThresholdMarksFifteenPercentLow() async {
        let notifier = RecordingLowSpaceNotifier()
        let viewModel = makeViewModel(
            samples: [DiskSpaceInfo(totalBytes: 100, freeBytes: 15)],
            config: ScheduledScanConfig(lowSpaceThresholdPercent: 20, notifyOnLowSpace: false),
            notifier: notifier
        )
        viewModel.start()
        await viewModel.monitorTask?.value
        viewModel.scheduledCheckTask?.cancel()

        #expect(viewModel.lowSpaceThresholdPercent == 20)
        #expect(viewModel.isLowSpace)
        #expect(notifier.notificationCount == 0)
    }

    @Test("连续三次低于阈值只通知一次，恢复后再跌破通知第二次")
    func lowSpaceEpisodeNotifiesTwice() async {
        let samples = [15, 15, 15, 50, 15].map {
            DiskSpaceInfo(totalBytes: 100, freeBytes: Int64($0))
        }
        let notifier = RecordingLowSpaceNotifier()
        let viewModel = makeViewModel(
            samples: samples,
            config: ScheduledScanConfig(lowSpaceThresholdPercent: 20, notifyOnLowSpace: true),
            notifier: notifier
        )
        viewModel.start()
        await viewModel.monitorTask?.value
        viewModel.scheduledCheckTask?.cancel()

        #expect(notifier.notificationCount == 2)
        #expect(viewModel.isLowSpace)
    }

    @Test("24 小时内的后台结果不触发新扫描")
    func freshCachedResultsDoNotRequestScan() async {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let viewModel = makeViewModel(
            samples: [],
            config: ScheduledScanConfig(lastScanDate: now.addingTimeInterval(-23 * 60 * 60)),
            notifier: RecordingLowSpaceNotifier()
        )
        var shown = 0
        viewModel.onShowCachedResults = { _ in shown += 1 }
        viewModel.onPromptRescan = { Issue.record("24 小时内不应提示重扫") }
        await viewModel.openScheduledResults(now: now)

        #expect(viewModel.scanRequestCount == 0)
        #expect(shown == 1)
    }

    @Test("超过 24 小时的结果提示重扫且不打开缓存")
    func staleCachedResultsPromptRescan() async {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let viewModel = makeViewModel(
            samples: [],
            config: ScheduledScanConfig(
                lastScanDate: now.addingTimeInterval(-(24 * 60 * 60 + 1))
            ),
            notifier: RecordingLowSpaceNotifier()
        )
        var prompted = false
        viewModel.onShowCachedResults = { _ in Issue.record("过期结果不应直接打开") }
        viewModel.onPromptRescan = { prompted = true }
        await viewModel.openScheduledResults(now: now)

        #expect(viewModel.scanRequestCount == 1)
        #expect(prompted)
    }

    private func makeViewModel(
        samples: [DiskSpaceInfo],
        config: ScheduledScanConfig,
        notifier: RecordingLowSpaceNotifier
    ) -> MenuBarViewModel {
        MenuBarViewModel(
            monitoring: ScriptedDiskSpaceMonitor(samples: samples),
            configuration: FixedScheduledScanConfiguration(config: config, results: []),
            notifier: notifier
        )
    }
}

private struct FixedScheduledScanConfiguration: ScheduledScanConfiguring {
    let config: ScheduledScanConfig
    let results: [ScanResult]

    func currentConfig() async -> ScheduledScanConfig { config }

    func lastResults() async -> [ScanResult] { results }
}

private struct ScriptedDiskSpaceMonitor: MenuBarDiskMonitoring {
    let samples: [DiskSpaceInfo]

    func start(interval: TimeInterval) async {}

    var updates: AsyncStream<DiskSpaceInfo> {
        get async {
            let queued = samples
            return AsyncStream { continuation in
                for sample in queued {
                    continuation.yield(sample)
                }
                continuation.finish()
            }
        }
    }

    func refresh() async {}
}

private final class RecordingLowSpaceNotifier: LowSpaceNotifying, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var notificationCount: Int { readCount() }

    func notifyLowSpace(freeSpace: String, candidateBytes: Int64) async {
        increment()
    }

    private func readCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    private func increment() {
        lock.lock()
        defer { lock.unlock() }
        count += 1
    }
}
