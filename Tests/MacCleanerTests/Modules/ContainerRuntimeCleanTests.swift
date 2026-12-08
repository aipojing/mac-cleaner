import Foundation
import Testing
@testable import MacCleanerCore

/// M5 容器运行时清理（A5.3、A5.5 与宿主机磁盘回缩检查）。全部通过 `MockShellExecutor`。
@Suite("容器运行时清理")
struct ContainerRuntimeCleanTests {
    private func scannedItems(home: TemporaryHome, shell: MockShellExecutor) async throws -> [CleanableItem] {
        try await ContainerRuntimeScanTests.module(home: home, shell: shell)
            .scan(context: ScanContext())
            .items
    }

    private func commandLines(_ shell: MockShellExecutor) -> [String] {
        shell.executedCommands.map { ([$0.command] + $0.arguments).joined(separator: " ") }
    }

    private func cleaner(
        home: TemporaryHome,
        shell: MockShellExecutor,
        sizes: HostDiskSizeSequence = HostDiskSizeSequence([:]),
        colima: String? = "colima"
    ) -> ContainerRuntimeCleaner {
        ContainerRuntimeCleaner(
            shell: shell,
            docker: "docker",
            colima: colima,
            home: home.path,
            measureAllocatedBytes: { sizes.next(for: $0) }
        )
    }

    @Test("指向远程端点的条目不执行 prune，并记为失败")
    func remoteEndpointItemIsRejectedWithoutPrune() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let item = CleanableItem(
            path: "docker-context:remote/build-cache",
            displayName: "remote",
            size: 10,
            category: .docker,
            subcategory: "container-runtime:build-cache",
            evidenceTags: [
                "build-cache", "container", "docker", "docker-engine",
                "docker-endpoint=ssh://host",
            ]
        )
        let shell = MockShellExecutor()

        let report = await cleaner(home: home, shell: shell).clean(items: [item], dryRun: false)

        #expect(shell.executedCommands.isEmpty)
        #expect(report.deleted.isEmpty)
        let failure = try #require(report.failed.first)
        #expect(failure.path == item.path)
        #expect(failure.error.contains("远程上下文"))
    }

    @Test("空端点的条目按不可清理拒绝")
    func emptyEndpointItemIsRejectedWithoutPrune() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let item = CleanableItem(
            path: "docker-context:blank/build-cache",
            displayName: "blank",
            size: 10,
            category: .docker,
            subcategory: "container-runtime:build-cache",
            evidenceTags: [
                "build-cache", "container", "docker", "docker-engine",
                "docker-endpoint=",
            ]
        )
        let shell = MockShellExecutor()

        let report = await cleaner(home: home, shell: shell).clean(items: [item], dryRun: false)

        #expect(shell.executedCommands.isEmpty)
        #expect(report.failed.count == 1)
        #expect(report.deleted.isEmpty)
    }

    @Test("A5.3 清理构建缓存恰好执行带对应 --context 的 docker builder prune -f")
    func buildCacheUsesContextScopedBuilderPrune() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let scanShell = ContainerRuntimeScanTests.stubbedShell()
        let items = try await scannedItems(home: home, shell: scanShell)
        let buildCache = try #require(items.first { $0.path == "docker-context:orbstack/build-cache" })

        let shell = MockShellExecutor()
        shell.setResponse(
            for: "docker --context orbstack builder prune -f",
            stdout: "Total reclaimed space: 3.1GB\n"
        )
        let module = DockerModule(
            homeDirectory: home.url,
            shell: shell,
            toolLocator: StaticContainerToolLocator(docker: "docker", colima: "colima")
        )
        let report = try await module.clean(items: [buildCache], dryRun: false)

        #expect(commandLines(shell) == ["docker --context orbstack builder prune -f"])
        #expect(report.successCount == 1)
        #expect(report.deletedItems.first?.expectedSize == 3_296_000_000)
        #expect(report.deletedItems.first?.actualFreed == 3_100_000_000)
    }

    @Test("A5.5 清理全部条目类型时，执行的命令里没有任何 volume")
    func noCommandEverTouchesVolumes() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let items = try await scannedItems(home: home, shell: ContainerRuntimeScanTests.stubbedShell())
        #expect(items.contains { $0.path == "docker-context:colima/volumes" })

        let shell = MockShellExecutor()
        for action in ContainerPruneAction.allCases {
            for context in ["colima", "orbstack"] {
                shell.setResponse(
                    for: (["docker", "--context", context] + action.dockerArguments).joined(separator: " "),
                    stdout: "Total reclaimed space: 0B"
                )
            }
        }
        let report = await cleaner(home: home, shell: shell, colima: nil).clean(items: items, dryRun: false)

        let commands = commandLines(shell)
        #expect(!commands.isEmpty)
        for command in commands {
            #expect(!command.lowercased().contains("volume"), "\(command)")
        }
        for action in ContainerPruneAction.allCases {
            #expect(!action.dockerArguments.joined(separator: " ").lowercased().contains("volume"))
        }
        // 说明条目（数据卷）被拒绝，而不是被执行
        #expect(report.failed.contains { $0.path == "docker-context:colima/volumes" })
    }

    @Test("同时选中全部未使用镜像与其悬空镜像子条目：只执行父条目的 prune -a")
    func coveredDanglingItemIsNotRunTwice() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let items = try await scannedItems(home: home, shell: ContainerRuntimeScanTests.stubbedShell())
        let selected = items.filter { $0.path.hasPrefix("docker-context:colima/unused-images") }
        #expect(selected.count == 2)

        let shell = MockShellExecutor()
        shell.setResponse(for: "docker --context colima image prune -a -f", stdout: "Total reclaimed space: 1GB")
        let report = await cleaner(home: home, shell: shell, colima: nil).clean(items: selected, dryRun: false)

        #expect(commandLines(shell) == ["docker --context colima image prune -a -f"])
        #expect(report.deleted.count == 1)
    }

    @Test("试运行不执行任何 docker 或 colima 命令")
    func dryRunRunsNothing() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let items = try await scannedItems(home: home, shell: ContainerRuntimeScanTests.stubbedShell())
            .filter { CleanupSelectionPolicy.isSelectable($0) }

        let shell = MockShellExecutor()
        let report = await cleaner(home: home, shell: shell).clean(items: items, dryRun: true)
        #expect(shell.executedCommands.isEmpty)
        #expect(report.failed.isEmpty)
        #expect(report.deleted.allSatisfy { !$0.verified && $0.actualFreed == 0 })
    }

    @Test("prune 失败时记为失败项并带上 docker 的错误输出")
    func failedPruneIsReported() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let items = try await scannedItems(home: home, shell: ContainerRuntimeScanTests.stubbedShell())
        let buildCache = try #require(items.first { $0.path == "docker-context:orbstack/build-cache" })

        let shell = MockShellExecutor()
        shell.setResponse(for: "docker --context orbstack builder prune -f", stderr: "daemon gone", exitCode: 1)
        let report = await cleaner(home: home, shell: shell).clean(items: [buildCache], dryRun: false)

        #expect(report.deleted.isEmpty)
        #expect(report.failed.first?.error.contains("daemon gone") == true)
        #expect(report.failed.first?.expectedSize == buildCache.size)
    }

    @Test("Colima：清理后宿主机磁盘未下降时，在该 profile 内执行一次 fstrim 并记录前后占用")
    func colimaRunsFstrimWhenHostDiskDoesNotShrink() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let items = try await scannedItems(home: home, shell: ContainerRuntimeScanTests.stubbedShell())
        let buildCache = try #require(items.first { $0.path == "docker-context:colima/build-cache" })
        let datadisk = home.path(".colima/_lima/_disks/colima/datadisk")
        let sizes = HostDiskSizeSequence([datadisk: [10_000_000_000, 10_000_000_000, 9_000_000_000]])

        let shell = MockShellExecutor()
        shell.setResponse(for: "docker --context colima builder prune -f", stdout: "Total reclaimed space: 96.25MB")
        shell.setResponse(for: "colima ssh --profile default -- sudo fstrim -a", stdout: "")
        let report = await cleaner(home: home, shell: shell, sizes: sizes).clean(items: [buildCache], dryRun: false)

        #expect(commandLines(shell) == [
            "docker --context colima builder prune -f",
            "colima ssh --profile default -- sudo fstrim -a",
        ])
        #expect(report.notes.contains { $0.contains("fstrim") && $0.contains("colima") })
        #expect(report.hostDiskChanges == [
            ContainerHostDiskChange(context: "colima", before: 10_000_000_000, afterPrune: 10_000_000_000, afterTrim: 9_000_000_000),
        ])
    }

    @Test("Colima：清理后宿主机磁盘已下降时不执行 fstrim")
    func colimaSkipsFstrimWhenHostDiskShrinks() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let items = try await scannedItems(home: home, shell: ContainerRuntimeScanTests.stubbedShell())
        let buildCache = try #require(items.first { $0.path == "docker-context:colima/build-cache" })
        let datadisk = home.path(".colima/_lima/_disks/colima/datadisk")
        let sizes = HostDiskSizeSequence([datadisk: [10_000_000_000, 9_500_000_000]])

        let shell = MockShellExecutor()
        shell.setResponse(for: "docker --context colima builder prune -f", stdout: "Total reclaimed space: 96.25MB")
        let report = await cleaner(home: home, shell: shell, sizes: sizes).clean(items: [buildCache], dryRun: false)

        #expect(commandLines(shell) == ["docker --context colima builder prune -f"])
        #expect(report.hostDiskChanges.first?.afterTrim == nil)
        #expect(report.hostDiskChanges.first?.afterPrune == 9_500_000_000)
    }

    @Test("Colima：找不到 colima 命令时不执行 fstrim，并说明原因")
    func missingColimaIsExplained() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let items = try await scannedItems(home: home, shell: ContainerRuntimeScanTests.stubbedShell())
        let buildCache = try #require(items.first { $0.path == "docker-context:colima/build-cache" })
        let datadisk = home.path(".colima/_lima/_disks/colima/datadisk")
        let sizes = HostDiskSizeSequence([datadisk: [10_000_000_000, 10_000_000_000]])

        let shell = MockShellExecutor()
        shell.setResponse(for: "docker --context colima builder prune -f", stdout: "Total reclaimed space: 0B")
        let report = await cleaner(home: home, shell: shell, sizes: sizes, colima: nil)
            .clean(items: [buildCache], dryRun: false)

        #expect(commandLines(shell) == ["docker --context colima builder prune -f"])
        #expect(report.notes.contains { $0.contains("colima") && $0.contains("未找到") })
    }

    @Test("模块清理报告带上宿主机磁盘说明")
    func moduleReportCarriesNotes() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let items = try await scannedItems(home: home, shell: ContainerRuntimeScanTests.stubbedShell())
        let buildCache = try #require(items.first { $0.path == "docker-context:colima/build-cache" })

        let shell = MockShellExecutor()
        shell.setResponse(for: "docker --context colima builder prune -f", stdout: "Total reclaimed space: 0B")
        let module = DockerModule(
            homeDirectory: home.url,
            shell: shell,
            toolLocator: StaticContainerToolLocator(docker: "docker", colima: nil)
        )
        let report = try await module.clean(items: [buildCache], dryRun: false)
        #expect(!report.notes.isEmpty)
        let facts = CleanupRunFacts(reports: [report], dryRun: false)
        #expect(facts.notes == report.notes)
        let lines = CleanupCLIPresentation.lines(for: facts) { "\($0)" }
        #expect(lines.contains { report.notes.contains($0) })
    }
}

/// 按路径依次返回预置的宿主机占用值；用完后返回 nil。
final class HostDiskSizeSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: [Int64]]

    init(_ values: [String: [Int64]]) {
        self.values = values
    }

    func next(for path: String) -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        guard var queue = values[path], !queue.isEmpty else { return nil }
        let value = queue.removeFirst()
        values[path] = queue
        return value
    }
}
