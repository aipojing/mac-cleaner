import Testing
import Foundation
@testable import MacCleanerCore

@Suite("ScheduledScanConfig Tests")
struct ScheduledScanConfigTests {

    @Test("Default config is disabled")
    func defaultDisabled() {
        let config = ScheduledScanConfig.disabled
        #expect(!config.enabled)
    }

    @Test("Daily preset has 86400 second interval")
    func dailyPreset() {
        let config = ScheduledScanConfig.daily
        #expect(config.enabled)
        #expect(config.intervalSeconds == 86400)
    }

    @Test("Weekly preset has 604800 second interval")
    func weeklyPreset() {
        let config = ScheduledScanConfig.weekly
        #expect(config.enabled)
        #expect(config.intervalSeconds == 604800)
    }

    @Test("withLastScanDate returns new copy with date set")
    func withLastScanDate() {
        let config = ScheduledScanConfig.daily
        let now = Date()
        let updated = config.withLastScanDate(now)
        #expect(updated.lastScanDate == now)
        #expect(updated.enabled == config.enabled)
        #expect(config.lastScanDate == nil) // original unchanged
    }

    @Test("withEnabled returns new copy toggled")
    func withEnabled() {
        let config = ScheduledScanConfig.daily
        let disabled = config.withEnabled(false)
        #expect(!disabled.enabled)
        #expect(config.enabled) // original unchanged
    }

    @Test("Config is Codable")
    func configCodable() throws {
        let config = ScheduledScanConfig(
            enabled: true,
            intervalSeconds: 3600,
            lowSpaceThresholdPercent: 15,
            notifyOnLowSpace: true,
            lastScanDate: Date()
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(config)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(ScheduledScanConfig.self, from: data)

        #expect(decoded.enabled)
        #expect(decoded.intervalSeconds == 3600)
        #expect(decoded.lowSpaceThresholdPercent == 15)
    }
}

@Suite("ScheduledScanService Tests")
struct ScheduledScanServiceTests {

    @Test("Service starts with loaded or default config")
    func serviceStartup() async {
        let tempPath = NSTemporaryDirectory() + "sched-test-\(UUID().uuidString).json"
        defer { try? FileManager.default.removeItem(atPath: tempPath) }

        let service = ScheduledScanService(storePath: tempPath)
        let config = await service.currentConfig
        #expect(!config.enabled) // default is disabled
    }

    @Test("Service persists config updates")
    func persistsConfig() async {
        let tempPath = NSTemporaryDirectory() + "sched-test-\(UUID().uuidString).json"
        defer { try? FileManager.default.removeItem(atPath: tempPath) }

        let service1 = ScheduledScanService(storePath: tempPath, schedulingEnabled: false)
        await service1.updateConfig(.daily)

        let service2 = ScheduledScanService(storePath: tempPath, schedulingEnabled: false)
        let loaded = await service2.currentConfig
        #expect(loaded.enabled)
        #expect(loaded.intervalSeconds == 86400)
    }
}

@Suite("Scheduled scan candidate stats")
struct ScheduledScanCandidateTests {
    @Test("定时扫描统计全部过滤后候选，不称为推荐空间")
    func scheduledScanStoresCandidateBytes() async {
        let tempPath = NSTemporaryDirectory() + "sched-cand-\(UUID().uuidString).json"
        defer { try? FileManager.default.removeItem(atPath: tempPath) }

        let service = ScheduledScanService(storePath: tempPath)
        let module = FixtureCleanerModule(
            identifier: .systemLogs,
            items: [
                CleanableItem(
                    path: "/tmp/log-a",
                    displayName: "log-a",
                    size: 42,
                    category: .systemLogs,
                    evidenceTags: ["log", "diagnostic"]
                ),
            ]
        )
        _ = await service.performScanForTesting(modules: [module])
        #expect(await service.lastScanCandidateBytes == 42)
    }

    @Test("扫描被取消后不更新时间和候选字节")
    func cancelledScanKeepsPreviousRecord() async {
        let tempPath = NSTemporaryDirectory() + "sched-cancel-\(UUID().uuidString).json"
        defer { try? FileManager.default.removeItem(atPath: tempPath) }

        let service = ScheduledScanService(storePath: tempPath, schedulingEnabled: false)
        let module = FixtureCleanerModule(
            identifier: .systemLogs,
            items: [
                CleanableItem(
                    path: "/tmp/log-a",
                    displayName: "log-a",
                    size: 42,
                    category: .systemLogs,
                    evidenceTags: ["log"]
                ),
            ]
        )
        _ = await service.performScanForTesting(modules: [module])
        let recordedDate = await service.currentConfig.lastScanDate
        let recordedBytes = await service.lastScanCandidateBytes

        let signal = ScanStartSignal()
        let task = Task {
            await service.performScanForTesting(modules: [HangingCleanerModule(signal: signal)])
        }
        await signal.wait()
        task.cancel()
        _ = await task.value

        #expect(await service.currentConfig.lastScanDate == recordedDate)
        #expect(await service.lastScanCandidateBytes == recordedBytes)
    }

    @Test("保存后新建服务实例读到上次候选字节")
    func candidateBytesReloadFromConfig() async {
        let tempPath = NSTemporaryDirectory() + "sched-reload-\(UUID().uuidString).json"
        defer { try? FileManager.default.removeItem(atPath: tempPath) }

        let service = ScheduledScanService(storePath: tempPath, schedulingEnabled: false)
        let module = FixtureCleanerModule(
            identifier: .systemLogs,
            items: [
                CleanableItem(
                    path: "/tmp/log-a",
                    displayName: "log-a",
                    size: 42,
                    category: .systemLogs,
                    evidenceTags: ["log"]
                ),
            ]
        )
        _ = await service.performScanForTesting(modules: [module])

        let reloaded = ScheduledScanService(storePath: tempPath, schedulingEnabled: false)
        #expect(await reloaded.lastScanCandidateBytes == 42)
        #expect(await reloaded.currentConfig.lastScanDate != nil)
    }
}

private actor ScanStartSignal {
    private var started = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func mark() {
        started = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }

    func wait() async {
        if started { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

private struct HangingCleanerModule: CleanerModule {
    let signal: ScanStartSignal
    let identifier: ModuleIdentifier = .systemLogs
    let displayName = "Hang"
    let description = "hangs until cancelled"

    func isAvailable() -> Bool { true }

    func scan(context: ScanContext) async throws -> ScanResult {
        await signal.mark()
        try await Task.sleep(for: .seconds(30))
        return ScanResult(module: identifier, items: [], scanDuration: 0)
    }

    func clean(items: [CleanableItem], dryRun: Bool) async throws -> CleanupReport {
        CleanupReport(module: identifier)
    }
}
