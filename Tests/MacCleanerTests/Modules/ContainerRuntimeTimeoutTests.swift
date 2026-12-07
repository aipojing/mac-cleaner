import Foundation
import Testing
@testable import MacCleanerCore

/// docker daemon 卡住（命令不返回）时：扫描类命令按时限放弃并记为 issue，
/// 不影响其他上下文；清理类命令不使用扫描时限。
@Suite("容器运行时命令超时")
struct ContainerRuntimeTimeoutTests {
    private func module(home: TemporaryHome, shell: any ShellExecutor, timeout: Duration) -> DockerModule {
        DockerModule(
            homeDirectory: home.url,
            shell: shell,
            toolLocator: StaticContainerToolLocator(docker: "docker", colima: "colima"),
            scanCommandTimeout: timeout
        )
    }

    @Test("默认扫描时限为 15 秒")
    func defaultScanTimeoutIsFifteenSeconds() {
        #expect(DockerModule.defaultScanCommandTimeout == .seconds(15))
    }

    @Test("某上下文的 system df 卡住：记一条 timed-out issue，其他上下文照常产出条目")
    func stuckContextIsRecordedAndOthersContinue() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let shell = StallingShellExecutor(
            base: ContainerRuntimeScanTests.stubbedShell(),
            stalled: ["docker --context colima system df --format json"]
        )

        let clock = ContinuousClock()
        let start = clock.now
        let result = try await module(home: home, shell: shell, timeout: .milliseconds(200))
            .scan(context: ScanContext())

        #expect(clock.now - start < .seconds(10))
        let issue = try #require(result.issues.first { $0.path == "docker-context:colima" })
        #expect(issue.reason == .timedOut)
        #expect(issue.message.contains("未响应"))
        #expect(!result.items.contains { $0.path.hasPrefix("docker-context:colima/") })
        #expect(result.items.contains { $0.path == "docker-context:orbstack/build-cache" })
    }

    @Test("context ls 卡住：记一条 timed-out issue，不产出运行时条目")
    func stuckContextListIsRecorded() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let shell = StallingShellExecutor(
            base: ContainerRuntimeScanTests.stubbedShell(),
            stalled: ["docker context ls --format json"]
        )

        let result = try await module(home: home, shell: shell, timeout: .milliseconds(200))
            .scan(context: ScanContext())

        #expect(result.issues.map(\.reason) == [.timedOut])
        #expect(result.issues.first?.path == "docker")
        #expect(!result.items.contains { $0.path.hasPrefix(ContainerRuntimeItem.scheme) })
    }

    @Test("system df -v 卡住：不产出悬空镜像条目，记 timed-out issue，其余条目照常")
    func stuckVerboseDFIsRecorded() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let shell = StallingShellExecutor(
            base: ContainerRuntimeScanTests.stubbedShell(),
            stalled: ["docker --context colima system df -v --format json"]
        )

        let result = try await module(home: home, shell: shell, timeout: .milliseconds(200))
            .scan(context: ScanContext())

        #expect(result.issues.map(\.reason) == [.timedOut])
        #expect(!result.items.contains { $0.path == "docker-context:colima/unused-images/dangling-images" })
        #expect(result.items.contains { $0.path == "docker-context:colima/unused-images" })
    }

    @Test("prune 清理不受扫描时限约束：耗时超过扫描时限的 prune 照常完成")
    func pruneIsNotBoundByScanTimeout() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let items = try await ContainerRuntimeScanTests.module(
            home: home,
            shell: ContainerRuntimeScanTests.stubbedShell()
        ).scan(context: ScanContext()).items
        let buildCache = try #require(items.first { $0.path == "docker-context:orbstack/build-cache" })
        let mock = MockShellExecutor()
        mock.setResponse(for: "docker --context orbstack builder prune -f", stdout: "Total reclaimed space: 1GB\n")
        let slow = DelayedShellExecutor(base: mock, delay: .milliseconds(600))

        let report = try await module(home: home, shell: slow, timeout: .milliseconds(100))
            .clean(items: [buildCache], dryRun: false)

        #expect(report.failureCount == 0)
        #expect(report.successCount == 1)
    }

    @Test("构建缓存条目说明实际释放以 docker 输出为准，可能小于显示值")
    func buildCacheExplainsReclaimDifference() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let items = try await ContainerRuntimeScanTests.module(
            home: home,
            shell: ContainerRuntimeScanTests.stubbedShell()
        ).scan(context: ScanContext()).items
        let buildCache = try #require(items.first { $0.path == "docker-context:colima/build-cache" })

        #expect(buildCache.displayName.contains("实际释放以 docker 输出为准，可能小于显示值"))
        let others = items.filter { $0.path.hasPrefix(ContainerRuntimeItem.scheme) && !$0.path.hasSuffix("/build-cache") }
        #expect(!others.contains { $0.displayName.contains("实际释放以 docker 输出为准") })
    }
}

/// 每条命令延迟后再转交 `MockShellExecutor`（模拟耗时的 prune）。
struct DelayedShellExecutor: ShellExecutor {
    let base: MockShellExecutor
    let delay: Duration

    func run(_ command: String, arguments: [String]) async throws -> ShellOutput {
        try await Task.sleep(for: delay)
        return try await base.run(command, arguments: arguments)
    }
}
