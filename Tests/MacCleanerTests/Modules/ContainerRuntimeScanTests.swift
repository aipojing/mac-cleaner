import Foundation
import Testing
@testable import MacCleanerCore

/// M5 容器运行时扫描（A5.1、A5.2、A5.4、A5.6）。全部通过 `MockShellExecutor`，
/// 不调用真实 docker。
@Suite("容器运行时扫描")
struct ContainerRuntimeScanTests {
    static let contexts = """
    {"Current":true,"DockerEndpoint":"unix:///h/.colima/default/docker.sock","Name":"colima"}
    {"Current":false,"DockerEndpoint":"unix:///h/.orbstack/run/docker.sock","Name":"orbstack"}
    """

    static let colimaDF = """
    {"Reclaimable":"17.66GB (64%)","Size":"27.59GB","Type":"Images"}
    {"Reclaimable":"156.4MB (96%)","Size":"161.7MB","Type":"Containers"}
    {"Reclaimable":"8.529GB (75%)","Size":"11.27GB","Type":"Local Volumes"}
    {"Reclaimable":"96.25MB","Size":"176.1MB","Type":"Build Cache"}
    """

    static let orbDF = """
    {"Reclaimable":"0B (0%)","Size":"5.423GB","Type":"Images"}
    {"Reclaimable":"0B (0%)","Size":"16.38kB","Type":"Containers"}
    {"Reclaimable":"0B","Size":"0B","Type":"Local Volumes"}
    {"Reclaimable":"3.296GB","Size":"5.122GB","Type":"Build Cache"}
    """

    static let colimaVerbose = """
    {"Images":[{"Containers":"0","Repository":"<none>","Tag":"<none>","Size":"116MB","SharedSize":"85.3MB","UniqueSize":"30.61MB"}],
     "Containers":[],"Volumes":[],"BuildCache":[]}
    """

    static func stubbedShell() -> MockShellExecutor {
        let shell = MockShellExecutor()
        shell.setResponse(for: "docker context ls --format json", stdout: contexts)
        shell.setResponse(for: "docker --context colima system df --format json", stdout: colimaDF)
        shell.setResponse(for: "docker --context orbstack system df --format json", stdout: orbDF)
        shell.setResponse(for: "docker --context colima system df -v --format json", stdout: colimaVerbose)
        return shell
    }

    static func module(
        home: TemporaryHome,
        shell: MockShellExecutor,
        tools: StaticContainerToolLocator = StaticContainerToolLocator(docker: "docker", colima: "colima")
    ) -> DockerModule {
        DockerModule(homeDirectory: home.url, shell: shell, toolLocator: tools)
    }

    private func runtimeItems(_ result: ScanResult) -> [CleanableItem] {
        result.items.filter { ContainerRuntimeItem.reference(of: $0) != nil }
    }

    @Test("只有 unix 端点产出可勾选条目，远程与空端点只作说明")
    func remoteAndEmptyEndpointsStayInformational() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let shell = MockShellExecutor()
        shell.setResponse(for: "docker context ls --format json", stdout: """
        {"DockerEndpoint":"ssh://host","Name":"remote-ssh"}
        {"DockerEndpoint":"tcp://1.2.3.4:2375","Name":"remote-tcp"}
        {"DockerEndpoint":"unix:///h/.colima/default/docker.sock","Name":"local"}
        {"DockerEndpoint":"","Name":"blank"}
        """)
        shell.setResponse(for: "docker --context local system df --format json", stdout: Self.orbDF)

        let result = try await Self.module(home: home, shell: shell).scan(context: ScanContext())
        let selectable = result.items.filter(CleanupSelectionPolicy.isSelectable)

        #expect(selectable.map(\.path) == ["docker-context:local/build-cache"])
        #expect(result.items.filter { !CleanupSelectionPolicy.isSelectable($0) }.map(\.displayName).sorted() == [
            "blank：远程上下文，不在此清理",
            "remote-ssh：远程上下文，不在此清理",
            "remote-tcp：远程上下文，不在此清理",
        ])
        let commands = shell.executedCommands.map { $0.arguments.joined(separator: " ") }
        #expect(commands.allSatisfy { command in
            !command.contains("remote-ssh") && !command.contains("remote-tcp") && !command.contains("blank")
        })
    }

    @Test("A5.1 两个上下文按可回收量大于 0 产出条目，大小与 system df 一致")
    func producesItemsPerContextWithReportedSizes() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let shell = Self.stubbedShell()

        let result = try await Self.module(home: home, shell: shell).scan(context: ScanContext())
        let byPath = Dictionary(uniqueKeysWithValues: runtimeItems(result).map { ($0.path, $0) })

        #expect(byPath["docker-context:colima/build-cache"]?.size == 96_250_000)
        #expect(byPath["docker-context:colima/unused-images"]?.size == 17_660_000_000)
        #expect(byPath["docker-context:colima/unused-images/dangling-images"]?.size == 30_610_000)
        #expect(byPath["docker-context:colima/stopped-containers"]?.size == 156_400_000)
        #expect(byPath["docker-context:orbstack/build-cache"]?.size == 3_296_000_000)
        // orbstack 的镜像与容器可回收量为 0：不产出，也不查询 -v
        #expect(byPath["docker-context:orbstack/unused-images"] == nil)
        #expect(byPath["docker-context:orbstack/stopped-containers"] == nil)
        #expect(!shell.executedCommands.contains { $0.arguments.contains("orbstack") && $0.arguments.contains("-v") })
        #expect(result.issues.isEmpty)
        for item in runtimeItems(result) {
            #expect(item.category == .docker)
            #expect(item.fileIdentity == nil)
        }
        #expect(byPath["docker-context:colima/build-cache"]?.evidenceTags.contains("colima") == true)
        #expect(byPath["docker-context:orbstack/build-cache"]?.evidenceTags.contains("orbstack") == true)
    }

    @Test("A5.1 数据卷只作说明条目展示：大小为 0、不可选择")
    func volumesAreInformationalOnly() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }

        let result = try await Self.module(home: home, shell: Self.stubbedShell()).scan(context: ScanContext())
        let volumes = try #require(result.items.first { $0.path == "docker-context:colima/volumes" })
        #expect(volumes.size == 0)
        #expect(volumes.displayName.contains("11.27GB"))
        #expect(!CleanupSelectionPolicy.isSelectable(volumes))
        #expect(!CleanupSelectionPolicy.isBulkEligible(volumes))
        // orbstack 数据卷为 0B：不产出说明条目
        #expect(!result.items.contains { $0.path == "docker-context:orbstack/volumes" })
    }

    @Test("悬空镜像是全部未使用镜像的子条目：模块合计不重复计数")
    func danglingImagesAreCoveredByUnusedImages() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }

        let result = try await Self.module(home: home, shell: Self.stubbedShell()).scan(context: ScanContext())
        let dangling = try #require(result.items.first { $0.path.hasSuffix("/dangling-images") })
        #expect(dangling.evidenceTags.contains(CandidateCoverage.subArtifactTag))
        #expect(result.totalSize == 96_250_000 + 17_660_000_000 + 156_400_000 + 3_296_000_000)
    }

    @Test("A5.2 上下文命令失败时产出 runtime-stopped 说明条目与 issue，不调用任何启动命令")
    func unreachableContextProducesStoppedItem() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let shell = Self.stubbedShell()
        shell.setResponse(
            for: "docker --context orbstack system df --format json",
            stderr: "failed to connect to the docker API at unix:///h/.orbstack/run/docker.sock",
            exitCode: 1
        )

        let result = try await Self.module(home: home, shell: shell).scan(context: ScanContext())
        let stopped = try #require(result.items.first { $0.path == "docker-context:orbstack/runtime" })
        #expect(stopped.evidenceTags.contains("runtime-stopped"))
        #expect(stopped.size == 0)
        #expect(!CleanupSelectionPolicy.isSelectable(stopped))
        #expect(!CleanupSelectionPolicy.isBulkEligible(stopped))
        #expect(result.issues.contains { $0.reason == .runtimeUnavailable && $0.path == "docker-context:orbstack" })
        // colima 的条目照常产出
        #expect(result.items.contains { $0.path == "docker-context:colima/build-cache" })

        let commands = shell.executedCommands.map { ([$0.command] + $0.arguments).joined(separator: " ") }
        for command in commands {
            #expect(command.hasPrefix("docker "), "\(command)")
            #expect(!command.contains(" start"), "\(command)")
            #expect(!command.contains("prune"), "\(command)")
        }
        #expect(!commands.contains { $0.hasPrefix("colima") || $0.hasPrefix("orb") })
    }

    @Test("A5.2 命令抛错（不可执行）同样记为未启动，而不是静默跳过")
    func throwingContextCommandIsRecorded() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let shell = MockShellExecutor()
        shell.setResponse(for: "docker context ls --format json", stdout: Self.contexts)
        shell.setResponse(for: "docker --context colima system df --format json", stdout: Self.colimaDF)
        shell.setResponse(for: "docker --context colima system df -v --format json", stdout: Self.colimaVerbose)
        // orbstack 的 system df 未打桩：MockShellExecutor 抛错

        let result = try await Self.module(home: home, shell: shell).scan(context: ScanContext())
        #expect(result.items.contains { $0.path == "docker-context:orbstack/runtime" })
        #expect(result.issues.contains { $0.path == "docker-context:orbstack" })
    }

    @Test("docker 命令不存在时写入 commandUnavailable issue，不产出运行时条目")
    func missingDockerIsReportedAsIssue() async throws {
        let home = try TemporaryHome.fixture(files: [".colima/default/colima.yaml": "cpu: 2"])
        defer { home.remove() }
        let shell = MockShellExecutor()

        let module = Self.module(
            home: home,
            shell: shell,
            tools: StaticContainerToolLocator(docker: nil, colima: nil)
        )
        let result = try await module.scan(context: ScanContext())
        #expect(runtimeItems(result).isEmpty)
        #expect(result.issues.contains { $0.reason == .commandUnavailable && $0.path == "docker" })
        #expect(shell.executedCommands.isEmpty)
    }

    @Test("context ls 失败时写入 issue")
    func failingContextListIsReported() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let shell = MockShellExecutor()
        shell.setResponse(for: "docker context ls --format json", stderr: "boom", exitCode: 1)

        let result = try await Self.module(home: home, shell: shell).scan(context: ScanContext())
        #expect(runtimeItems(result).isEmpty)
        #expect(result.issues.contains { $0.reason == .commandUnavailable && $0.message.contains("boom") })
    }

    @Test("system df -v 失败时不产出悬空镜像条目并记录 issue，其余条目照常")
    func failingVerboseDFIsReported() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let shell = Self.stubbedShell()
        shell.setResponse(for: "docker --context colima system df -v --format json", stderr: "nope", exitCode: 1)

        let result = try await Self.module(home: home, shell: shell).scan(context: ScanContext())
        #expect(!result.items.contains { $0.path.hasSuffix("/dangling-images") })
        #expect(result.items.contains { $0.path == "docker-context:colima/unused-images" })
        #expect(result.issues.contains { $0.path == "docker-context:colima" && $0.reason == .readFailed })
    }

    @Test("指向同一端点的多个上下文只统计一次")
    func duplicateEndpointsAreCountedOnce() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let shell = Self.stubbedShell()
        shell.setResponse(for: "docker context ls --format json", stdout: """
        {"DockerEndpoint":"unix:///h/.colima/default/docker.sock","Name":"colima"}
        {"DockerEndpoint":"unix:///h/.colima/default/docker.sock","Name":"colima-alias"}
        """)

        let result = try await Self.module(home: home, shell: shell).scan(context: ScanContext())
        #expect(!result.items.contains { $0.path.hasPrefix("docker-context:colima-alias/") })
        #expect(!shell.executedCommands.contains { $0.arguments.contains("colima-alias") })
    }

    @Test("虚拟路径经过 CandidateMerger 规范化后不变，清理仍能识别上下文与动作")
    func virtualPathsSurviveMerging() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }

        let result = try await Self.module(home: home, shell: Self.stubbedShell()).scan(context: ScanContext())
        let merged = CandidateMerger().merge(result.items)
        #expect(Set(merged.map(\.path)) == Set(result.items.map(\.path)))
        for item in merged where !item.evidenceTags.contains(ContainerRuntimeItem.informationalTag) {
            #expect(POSIXFileMetadataProvider.normalized(item.path) == item.path)
            #expect(ContainerRuntimeItem.reference(of: item) != nil, "\(item.path)")
        }
    }

    @Test("A5.4 全部未使用镜像与已停止的容器不具备批量资格；构建缓存与悬空镜像具备")
    func bulkEligibilityFollowsDesign() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }

        let result = try await Self.module(home: home, shell: Self.stubbedShell()).scan(context: ScanContext())
        func item(_ suffix: String) throws -> CleanableItem {
            try #require(result.items.first { $0.path == "docker-context:colima/\(suffix)" })
        }
        #expect(!CleanupSelectionPolicy.isBulkEligible(try item("unused-images")))
        #expect(!CleanupSelectionPolicy.isBulkEligible(try item("stopped-containers")))
        #expect(CleanupSelectionPolicy.isBulkEligible(try item("build-cache")))
        #expect(CleanupSelectionPolicy.isBulkEligible(try item("unused-images/dangling-images")))
        #expect(CleanupSelectionPolicy.isSelectable(try item("unused-images")))
    }

    @Test("A5.6 只存在 ~/.colima、没有 Docker Desktop 目录与 docker 命令时 isAvailable 为 true")
    func colimaDirectoryMakesModuleAvailable() throws {
        let home = try TemporaryHome.fixture(files: [".colima/default/colima.yaml": "cpu: 2"])
        defer { home.remove() }
        let none = StaticContainerToolLocator(docker: nil, colima: nil)
        #expect(DockerModule(homeDirectory: home.url, shell: MockShellExecutor(), toolLocator: none).isAvailable())

        let orb = try TemporaryHome.fixture(files: [".orbstack/run/.keep": ""])
        defer { orb.remove() }
        #expect(DockerModule(homeDirectory: orb.url, shell: MockShellExecutor(), toolLocator: none).isAvailable())

        let empty = try TemporaryHome.fixture()
        defer { empty.remove() }
        #expect(!DockerModule(homeDirectory: empty.url, shell: MockShellExecutor(), toolLocator: none).isAvailable())
        let withDocker = StaticContainerToolLocator(docker: "docker", colima: nil)
        #expect(DockerModule(homeDirectory: empty.url, shell: MockShellExecutor(), toolLocator: withDocker).isAvailable())
    }

    @Test("系统定位器按 PATH 与常见目录查找可执行的 docker / colima，忽略不可执行文件与相对目录")
    func systemLocatorFindsExecutablesOnSearchPath() throws {
        let home = try TemporaryHome.fixture(files: [
            "bin/docker": "#!/bin/sh\n",
            "bin/colima": "not executable",
            ".orbstack/bin/docker": "#!/bin/sh\n",
        ])
        defer { home.remove() }
        #expect(chmod(home.path("bin/docker"), 0o755) == 0)
        #expect(chmod(home.path(".orbstack/bin/docker"), 0o755) == 0)

        let onPath = SystemContainerToolLocator(home: home.path, searchPath: "relative/dir:\(home.path("bin"))")
        #expect(onPath.dockerExecutable == home.path("bin/docker"))
        let colima = onPath.colimaExecutable
        #expect(colima != home.path("bin/colima"))

        let orbOnly = SystemContainerToolLocator(home: home.path, searchPath: "")
        let docker = try #require(orbOnly.dockerExecutable)
        // /opt/homebrew/bin、/usr/local/bin 在本机可能存在 docker；否则命中 OrbStack 目录
        #expect(docker.hasSuffix("/docker"))
    }

    @Test("替代主目录且未注入工具定位时，不调用真实 docker")
    func isolatedHomeDoesNotTouchRealDocker() async throws {
        let home = try TemporaryHome.fixture(files: [".colima/default/colima.yaml": "cpu: 2"])
        defer { home.remove() }
        let result = try await DockerModule(homeDirectory: home.url).scan(context: ScanContext())
        #expect(runtimeItems(result).isEmpty)
        #expect(result.issues.contains { $0.reason == .commandUnavailable })
    }

    @Test("Docker Desktop 虚拟磁盘改为纯说明条目：不可选择，不具备批量资格")
    func dockerDesktopDiskImageIsInformational() async throws {
        let home = try TemporaryHome.fixture(files: [
            "Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw": "disk-image-content",
        ])
        defer { home.remove() }
        let none = StaticContainerToolLocator(docker: nil, colima: nil)
        let module = DockerModule(homeDirectory: home.url, shell: MockShellExecutor(), toolLocator: none)

        let result = try await module.scan(context: ScanContext())
        let disk = try #require(result.items.first { $0.subcategory == "disk-image" })
        #expect(!CleanupSelectionPolicy.isSelectable(disk))
        #expect(!CleanupSelectionPolicy.isBulkEligible(disk))
    }
}
