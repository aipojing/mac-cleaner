import Foundation
import MacCleanerCore
import UserNotifications

/// 菜单栏磁盘监控的可注入边界。生产环境包一层 `DiskSpaceMonitor`。
protocol MenuBarDiskMonitoring: Sendable {
    func start(interval: TimeInterval) async
    var updates: AsyncStream<DiskSpaceInfo> { get async }
    func refresh() async
}

struct DiskSpaceMonitorAdapter: MenuBarDiskMonitoring {
    let monitor: DiskSpaceMonitor

    func start(interval: TimeInterval) async {
        await monitor.start(interval: interval)
    }

    var updates: AsyncStream<DiskSpaceInfo> {
        get async { await monitor.updates }
    }

    func refresh() async {
        await monitor.refresh()
    }
}

protocol ScheduledScanConfiguring: Sendable {
    func currentConfig() async -> ScheduledScanConfig
    func lastResults() async -> [ScanResult]
}

struct SharedScheduledScanConfiguration: ScheduledScanConfiguring {
    func currentConfig() async -> ScheduledScanConfig {
        await ScheduledScanService.shared.currentConfig
    }

    func lastResults() async -> [ScanResult] {
        await ScheduledScanService.shared.lastScanResults
    }
}

protocol LowSpaceNotifying: Sendable {
    func notifyLowSpace(freeSpace: String, candidateBytes: Int64) async
}

struct UserNotificationLowSpaceNotifier: LowSpaceNotifying {
    func notifyLowSpace(freeSpace: String, candidateBytes: Int64) async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if settings.authorizationStatus != .authorized {
            let granted = (try? await center.requestAuthorization(options: [.alert, .badge])) ?? false
            guard granted else { return }
        }
        let content = UNMutableNotificationContent()
        content.title = "磁盘空间不足"
        content.body = "剩余 \(freeSpace)，发现候选占用空间 \(SizeFormatter.format(bytes: candidateBytes))"
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "low-space-\(Date().timeIntervalSince1970)",
            content: content,
            trigger: nil
        )
        try? await center.add(request)
    }
}

@Observable
@MainActor
final class MenuBarViewModel {
    var diskSpace: DiskSpaceInfo?
    var isScanning = false
    /// 后台扫描发现的候选占用空间（不含推荐/可回收判断）
    var candidateBytes: Int64 = 0
    /// 定时扫描是否已启用
    var isScheduledScanEnabled = false
    /// 菜单栏红色警告使用的可用空间阈值（百分比）。
    var lowSpaceThresholdPercent: Double = 10
    var onShowCachedResults: (@MainActor ([ScanResult]) -> Void)?
    var onPromptRescan: (@MainActor () -> Void)?
    /// 结果过期时请求新扫描的次数。24 小时内打开缓存不会增加。
    private(set) var scanRequestCount = 0

    private let monitor: any MenuBarDiskMonitoring
    private let configuration: any ScheduledScanConfiguring
    private let notifier: any LowSpaceNotifying
    private var episode = LowSpaceEpisode()
    /// `private(set)` 仅供测试观察任务是否被重复创建。
    private(set) var monitorTask: Task<Void, Never>?
    private(set) var scheduledCheckTask: Task<Void, Never>?

    init(
        monitor: DiskSpaceMonitor = .shared,
        configuration: any ScheduledScanConfiguring = SharedScheduledScanConfiguration(),
        notifier: any LowSpaceNotifying = UserNotificationLowSpaceNotifier()
    ) {
        self.monitor = DiskSpaceMonitorAdapter(monitor: monitor)
        self.configuration = configuration
        self.notifier = notifier
    }

    init(
        monitoring: any MenuBarDiskMonitoring,
        configuration: any ScheduledScanConfiguring = SharedScheduledScanConfiguration(),
        notifier: any LowSpaceNotifying = UserNotificationLowSpaceNotifier()
    ) {
        self.monitor = monitoring
        self.configuration = configuration
        self.notifier = notifier
    }

    func start() {
        // 幂等：MenuBarPopoverView.onAppear 每次打开 popover 都会调用 start()，
        // 已有任务在运行时直接返回，避免累积永久轮询任务。
        guard monitorTask == nil, scheduledCheckTask == nil else { return }

        monitorTask = Task {
            await monitor.start(interval: 300)
            for await info in await monitor.updates {
                await self.consume(info)
            }
        }

        // 启动定时扫描（如果已配置）
        Task {
            await ScheduledScanService.shared.startIfEnabled()
            isScheduledScanEnabled = await ScheduledScanService.shared.currentConfig.enabled
        }

        // 定期同步后台扫描结果
        scheduledCheckTask = Task {
            while !Task.isCancelled {
                let candidateBytes = await ScheduledScanService.shared.lastScanCandidateBytes
                self.candidateBytes = candidateBytes
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    func refresh() {
        Task {
            await monitor.refresh()
        }
    }

    /// 菜单栏「查看」：24 小时内直接交出后台结果，更旧则提示重扫。
    func openScheduledResults(now: Date = .now) async {
        let config = await configuration.currentConfig()
        if CachedScanFreshness.decide(lastScanDate: config.lastScanDate, now: now) == .fresh {
            let results = await configuration.lastResults()
            onShowCachedResults?(results)
            return
        }
        scanRequestCount += 1
        onPromptRescan?()
    }

    private func consume(_ info: DiskSpaceInfo) async {
        diskSpace = info
        let config = await configuration.currentConfig()
        lowSpaceThresholdPercent = config.lowSpaceThresholdPercent
        let low = LowSpacePolicy.isLow(
            freePercent: info.freePercent,
            thresholdPercent: config.lowSpaceThresholdPercent
        )
        guard config.notifyOnLowSpace, episode.observe(isLow: low) else { return }
        await notifier.notifyLowSpace(freeSpace: info.formattedFree, candidateBytes: candidateBytes)
    }

    func toggleScheduledScan(enabled: Bool) {
        Task {
            let current = await ScheduledScanService.shared.currentConfig
            await ScheduledScanService.shared.updateConfig(current.withEnabled(enabled))
            isScheduledScanEnabled = enabled
        }
    }

    var menuBarLabel: String {
        guard let info = diskSpace else { return "..." }
        return "\(info.formattedFree) 可用"
    }

    var isLowSpace: Bool {
        guard let info = diskSpace else { return false }
        return LowSpacePolicy.isLow(
            freePercent: info.freePercent,
            thresholdPercent: lowSpaceThresholdPercent
        )
    }

    var hasCandidateSpace: Bool {
        candidateBytes > 100 * 1024 * 1024 // 100MB+
    }
}
