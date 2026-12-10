import Foundation
import Testing
import MacCleanerCore
@testable import DevClean

private func proc(
    _ pid: Int32,
    name: String,
    path: String,
    cpu: Double = 0,
    memory: UInt64 = 0
) -> RunningProcess {
    RunningProcess.appFixture(
        pid: pid,
        name: name,
        path: path,
        cpuPercent: cpu,
        residentMemoryBytes: memory,
        identity: nil
    )
}

private let chromeMain = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
private let chromeGPU = "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework"
    + "/Versions/1/Helpers/Google Chrome Helper (GPU).app/Contents/MacOS/Google Chrome Helper (GPU)"
private let rustc = "/Users/x/.rustup/toolchains/stable/bin/rustc"

@Suite("Process grouping key")
struct ProcessGroupKeyTests {
    @Test("嵌套 .app 归到最外层 bundle")
    func nestedHelperUsesOutermostBundle() {
        let key = ProcessGrouping.key(for: proc(1, name: "Google Chrome Helper (GPU)", path: chromeGPU))
        #expect(key.id == "/Applications/Google Chrome.app")
        #expect(key.displayName == "Google Chrome")
    }

    @Test("bundle 主进程与 helper 键相同")
    func mainAndHelperShareKey() {
        let main = ProcessGrouping.key(for: proc(1, name: "Google Chrome", path: chromeMain))
        let helper = ProcessGrouping.key(for: proc(2, name: "Helper", path: chromeGPU))
        #expect(main == helper)
    }

    @Test("非 bundle 按可执行文件完整路径分组，显示进程名")
    func nonBundleUsesExecutablePath() {
        let key = ProcessGrouping.key(for: proc(1, name: "rustc", path: rustc))
        #expect(key.id == rustc)
        #expect(key.displayName == "rustc")
    }

    @Test("路径为空时按进程名分组")
    func emptyPathUsesName() {
        let a = ProcessGrouping.key(for: proc(1, name: "kernel_task", path: ""))
        let b = ProcessGrouping.key(for: proc(2, name: "kernel_task", path: ""))
        let c = ProcessGrouping.key(for: proc(3, name: "launchd", path: ""))
        #expect(a == b)
        #expect(a != c)
        #expect(a.displayName == "kernel_task")
    }

    @Test("仅以 .app 结尾的文件名片段不算 bundle 中间目录")
    func appSuffixOnlyCountsForDirectories() {
        let key = ProcessGrouping.key(for: proc(1, name: "tool", path: "/usr/local/bin/tool.app"))
        #expect(key.id == "/usr/local/bin/tool.app")
        #expect(key.displayName == "tool")
    }
}

@Suite("Process grouping")
struct ProcessGroupingTests {
    private let processes = [
        proc(1, name: "Google Chrome", path: chromeMain, cpu: 2, memory: 300),
        proc(2, name: "Google Chrome Helper (GPU)", path: chromeGPU, cpu: 10, memory: 200),
        proc(3, name: "rustc", path: rustc, cpu: 50, memory: 100),
        proc(4, name: "rustc", path: rustc, cpu: 40, memory: 150),
        proc(5, name: "Alpha", path: "/usr/bin/alpha", cpu: 1, memory: 1_000),
    ]

    @Test("合计 CPU、内存与进程数")
    func aggregatesTotals() throws {
        let groups = ProcessGrouping.groups(from: processes, sortKey: .memory, ascending: false)
        let chrome = try #require(groups.first { $0.displayName == "Google Chrome" })
        #expect(chrome.processes.count == 2)
        #expect(chrome.totalCPUPercent == 12)
        #expect(chrome.totalMemoryBytes == 500)
        let rust = try #require(groups.first { $0.displayName == "rustc" })
        #expect(rust.processes.count == 2)
        #expect(rust.totalCPUPercent == 90)
        #expect(rust.totalMemoryBytes == 250)
        #expect(groups.count == 3)
    }

    @Test("按合计内存降序，组内同键排序")
    func sortsByMemory() {
        let groups = ProcessGrouping.groups(from: processes, sortKey: .memory, ascending: false)
        #expect(groups.map(\.displayName) == ["Alpha", "Google Chrome", "rustc"])
        #expect(groups[1].processes.map(\.id) == [1, 2])
        #expect(groups[2].processes.map(\.id) == [4, 3])
    }

    @Test("按合计 CPU 排序，升序反转")
    func sortsByCPU() {
        let descending = ProcessGrouping.groups(from: processes, sortKey: .cpu, ascending: false)
        #expect(descending.map(\.displayName) == ["rustc", "Google Chrome", "Alpha"])
        #expect(descending[0].processes.map(\.id) == [3, 4])
        let ascending = ProcessGrouping.groups(from: processes, sortKey: .cpu, ascending: true)
        #expect(ascending.map(\.displayName) == ["Alpha", "Google Chrome", "rustc"])
        #expect(ascending[2].processes.map(\.id) == [4, 3])
    }

    @Test("按名称排序")
    func sortsByName() {
        let groups = ProcessGrouping.groups(from: processes, sortKey: .name, ascending: false)
        #expect(groups.map(\.displayName) == ["Alpha", "Google Chrome", "rustc"])
        #expect(groups[1].processes.map(\.name) == ["Google Chrome", "Google Chrome Helper (GPU)"])
    }

    @Test("单进程组只含一个成员")
    func singleProcessGroup() throws {
        let groups = ProcessGrouping.groups(from: processes, sortKey: .memory, ascending: false)
        let alpha = try #require(groups.first { $0.displayName == "Alpha" })
        #expect(alpha.processes.map(\.id) == [5])
        #expect(alpha.isSingleProcess)
        #expect(alpha.id == "/usr/bin/alpha")
    }

    @Test("空输入得到空分组")
    func emptyInput() {
        #expect(ProcessGrouping.groups(from: [], sortKey: .cpu, ascending: false).isEmpty)
    }
}

@MainActor
@Suite("Activity monitor grouped output")
struct ActivityMonitorGroupedViewModelTests {
    private func makeViewModel(_ processes: [RunningProcess]) async -> ActivityMonitorViewModel {
        let viewModel = ActivityMonitorViewModel(
            fetcher: StubProcessListFetcher(processes: processes),
            aiService: RecordingAIService()
        )
        await viewModel.refresh()
        return viewModel
    }

    @Test("视图模型输出按应用聚合的分组")
    func viewModelGroupsProcesses() async throws {
        let viewModel = await makeViewModel([
            proc(1, name: "Google Chrome", path: chromeMain, cpu: 2, memory: 300),
            proc(2, name: "Google Chrome Helper (GPU)", path: chromeGPU, cpu: 10, memory: 200),
            proc(3, name: "rustc", path: rustc, cpu: 50, memory: 100),
        ])
        #expect(viewModel.filteredGroups.map(\.displayName) == ["Google Chrome", "rustc"])
        #expect(viewModel.filteredGroups[0].totalMemoryBytes == 500)
        #expect(viewModel.processCount == 3)
        #expect(viewModel.totalMemoryUsage == 600)
    }

    @Test("排序键变化作用于分组合计值")
    func sortKeyAppliesToGroups() async {
        let viewModel = await makeViewModel([
            proc(1, name: "Google Chrome", path: chromeMain, cpu: 2, memory: 300),
            proc(2, name: "Google Chrome Helper (GPU)", path: chromeGPU, cpu: 10, memory: 200),
            proc(3, name: "rustc", path: rustc, cpu: 50, memory: 100),
        ])
        viewModel.sortKey = .cpu
        await viewModel.updateSearchResultsImmediatelyForTesting()
        #expect(viewModel.filteredGroups.map(\.displayName) == ["rustc", "Google Chrome"])
    }

    @Test("搜索过滤后只统计匹配进程")
    func searchOnlyCountsMatches() async throws {
        let viewModel = await makeViewModel([
            proc(1, name: "Google Chrome", path: chromeMain, cpu: 2, memory: 300),
            proc(2, name: "Google Chrome Helper (GPU)", path: chromeGPU, cpu: 10, memory: 200),
            proc(3, name: "rustc", path: rustc, cpu: 50, memory: 100),
        ])
        viewModel.searchText = "GPU"
        await viewModel.updateSearchResultsImmediatelyForTesting()
        let group = try #require(viewModel.filteredGroups.first)
        #expect(viewModel.filteredGroups.count == 1)
        #expect(group.displayName == "Google Chrome")
        #expect(group.processes.map(\.id) == [2])
        #expect(group.totalMemoryBytes == 200)
        #expect(group.totalCPUPercent == 10)
    }

    @Test("展开状态在刷新后保留")
    func expansionSurvivesRefresh() async {
        let viewModel = await makeViewModel([
            proc(3, name: "rustc", path: rustc, memory: 100),
            proc(4, name: "rustc", path: rustc, memory: 150),
        ])
        viewModel.setExpanded(true, groupID: rustc)
        await viewModel.refresh()
        #expect(viewModel.isExpanded(groupID: rustc))
        viewModel.setExpanded(false, groupID: rustc)
        #expect(!viewModel.isExpanded(groupID: rustc))
    }
}
