import Foundation
import Testing
import MacCleanerCore
@testable import DevClean

@MainActor
@Suite("Menu bar view model")
struct MenuBarViewModelTests {
    @Test("start 幂等：重复调用不替换也不新增轮询任务")
    func startIsIdempotent() {
        let monitor = DiskSpaceMonitor(spaceProvider: {
            DiskSpaceInfo(totalBytes: 500_000_000_000, freeBytes: 250_000_000_000)
        })
        let viewModel = MenuBarViewModel(monitor: monitor)

        viewModel.start()
        let firstMonitorTask = viewModel.monitorTask
        let firstCheckTask = viewModel.scheduledCheckTask
        #expect(firstMonitorTask != nil)
        #expect(firstCheckTask != nil)

        // popover 每次 onAppear 都会调用 start()
        viewModel.start()
        viewModel.start()

        #expect(viewModel.monitorTask == firstMonitorTask, "重复 start 不得替换磁盘监视任务")
        #expect(viewModel.scheduledCheckTask == firstCheckTask, "重复 start 不得累积定时同步轮询")
    }

    @Test("应用启动后即开始监控，不需要打开菜单栏弹窗")
    func launchStartsMonitoringWithoutPopover() async {
        let monitor = RecordingDiskSpaceMonitor()
        let viewModel = MenuBarViewModel(monitoring: monitor)
        _ = ApplicationLaunch(menuBarViewModel: viewModel)

        let deadline = ContinuousClock.now + .seconds(2)
        while monitor.startCount == 0, ContinuousClock.now < deadline {
            await Task.yield()
        }
        #expect(monitor.startCount == 1)
        #expect(viewModel.monitorTask != nil)
    }
}

private final class RecordingDiskSpaceMonitor: MenuBarDiskMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var starts = 0

    var startCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return starts
    }

    func start(interval: TimeInterval) async {
        lock.lock()
        starts += 1
        lock.unlock()
    }

    var updates: AsyncStream<DiskSpaceInfo> {
        get async { AsyncStream { $0.finish() } }
    }

    func refresh() async {}
}
