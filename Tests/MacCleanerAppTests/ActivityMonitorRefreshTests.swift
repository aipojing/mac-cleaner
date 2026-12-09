import Foundation
import Testing
import MacCleanerCore
@testable import DevClean

final class CountingProcessSubjectFactory: ProcessSubjectMaking, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var mainThreadCalls = 0
    private let inner = AIAssessmentSubjectFactory()

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    var mainThreadCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return mainThreadCalls
    }

    func processSubject(for process: RunningProcess) throws -> AIAssessmentSubject {
        lock.lock()
        calls += 1
        if Thread.isMainThread { mainThreadCalls += 1 }
        lock.unlock()
        return try inner.processSubject(for: process)
    }
}

final class CountingProcessFetcher: ProcessListFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var fetches = 0
    let processes: [RunningProcess]

    init(processes: [RunningProcess]) {
        self.processes = processes
    }

    var fetchCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return fetches
    }

    func fetchAll() async throws -> [RunningProcess] {
        lock.lock()
        fetches += 1
        lock.unlock()
        return processes
    }
}

@MainActor
@Suite("Activity monitor refresh")
struct ActivityMonitorRefreshTests {
    @Test("进程列表不变时第二轮刷新不再计算指纹")
    func unchangedProcessesDoNotRecomputeFingerprints() async {
        let factory = CountingProcessSubjectFactory()
        let viewModel = ActivityMonitorViewModel(
            fetcher: StubProcessListFetcher(processes: [.appFixture(), .appFixture(pid: 7)]),
            aiService: RecordingAIService(),
            subjectFactory: factory
        )
        await viewModel.refresh()
        let first = factory.callCount
        #expect(first == 2)
        #expect(factory.mainThreadCallCount == 0)

        await viewModel.refresh()
        #expect(factory.callCount == first)
        #expect(viewModel.searchIndexBuildCount == 0)
    }

    @Test("同一进程号换了启动时间后重新计算指纹")
    func reusedPIDRecomputesFingerprint() async {
        let factory = CountingProcessSubjectFactory()
        let fetcher = MutableProcessFetcher(processes: [
            .appFixture(pid: 7, identity: ProcessIdentity(
                pid: 7, executablePath: "/bin/a", startTimeTicks: 1
            ))
        ])
        let viewModel = ActivityMonitorViewModel(
            fetcher: fetcher,
            aiService: RecordingAIService(),
            subjectFactory: factory
        )
        await viewModel.refresh()
        fetcher.processes = [
            .appFixture(pid: 7, identity: ProcessIdentity(
                pid: 7, executablePath: "/bin/a", startTimeTicks: 2
            ))
        ]
        await viewModel.refresh()
        #expect(factory.callCount == 2)
    }

    @Test("有搜索词时搜索文档不在主线程构建")
    func searchDocumentsLeaveTheMainThread() async {
        let viewModel = ActivityMonitorViewModel(
            fetcher: StubProcessListFetcher(processes: [.appFixture()]),
            aiService: RecordingAIService()
        )
        await viewModel.refresh()
        viewModel.searchText = "Example"
        await viewModel.updateSearchResultsImmediatelyForTesting()
        #expect(viewModel.searchIndexBuildCount == 1)
        #expect(viewModel.lastSearchBuildWasOnMainThread == false)
        #expect(viewModel.filteredProcesses.count == 1)
    }

    @Test("窗口不可见时跳过自动刷新")
    func hiddenWindowSkipsRefresh() async {
        let fetcher = CountingProcessFetcher(processes: [.appFixture()])
        let viewModel = ActivityMonitorViewModel(
            fetcher: fetcher,
            aiService: RecordingAIService()
        )
        viewModel.refreshInterval = .milliseconds(40)
        viewModel.setWindowVisible(false)
        viewModel.startMonitoring()
        try? await Task.sleep(for: .milliseconds(160))
        #expect(fetcher.fetchCount == 1)
        viewModel.setWindowVisible(true)
        try? await Task.sleep(for: .milliseconds(140))
        let resumed = fetcher.fetchCount
        viewModel.stopMonitoring()
        #expect(resumed > 1)
    }
}

final class MutableProcessFetcher: ProcessListFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [RunningProcess]

    init(processes: [RunningProcess]) {
        stored = processes
    }

    var processes: [RunningProcess] {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }

    func fetchAll() async throws -> [RunningProcess] {
        processes
    }
}
