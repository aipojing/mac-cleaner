import Foundation
import Testing
import MacCleanerCore
@testable import DevClean

@MainActor
@Suite("Scan view model path polling lifecycle")
struct ScanViewModelPathPollingTests {
    @Test("重新启动扫描会取消上一次的路径轮询任务")
    func restartCancelsPreviousPollTask() async {
        let viewModel = ScanViewModel()
        // 空模块集：走快速失败分支，不触碰真实文件系统
        viewModel.selectedModuleIDs = []

        viewModel.startScan()
        let firstPoll = viewModel.pathPollTask
        #expect(firstPoll != nil)

        viewModel.startScan()
        #expect(firstPoll?.isCancelled == true, "旧轮询任务必须在 startScan 开头被取消")
        #expect(viewModel.pathPollTask != nil)

        await waitForFailure(viewModel)
        viewModel.cancel()
    }

    @Test("扫描失败路径会停掉路径轮询任务，不残留永久任务")
    func failureStopsPollTask() async {
        let viewModel = ScanViewModel()
        viewModel.selectedModuleIDs = []

        viewModel.startScan()
        let poll = viewModel.pathPollTask

        await waitForFailure(viewModel)

        if case .failed = viewModel.phase {} else {
            Issue.record("空模块集扫描应进入失败状态")
        }
        #expect(poll?.isCancelled == true)
        #expect(viewModel.pathPollTask == nil, "失败后不得残留永久 100ms 轮询任务")
    }

    @Test("路径超过阈值未变化才判定为停滞，路径变化后重新计时")
    func stallDetectorTracksPathChanges() {
        let start = Date(timeIntervalSince1970: 1_000)
        let threshold = ScanStallDetector.threshold
        let detector = ScanStallDetector(now: start).observing(path: "/a", now: start)

        #expect(!detector.isStalled(now: start.addingTimeInterval(threshold - 1)))
        #expect(detector.isStalled(now: start.addingTimeInterval(threshold)))

        let same = detector.observing(path: "/a", now: start.addingTimeInterval(threshold - 1))
        #expect(same.isStalled(now: start.addingTimeInterval(threshold)), "相同路径不得重置计时")

        let moved = detector.observing(path: "/b", now: start.addingTimeInterval(threshold - 1))
        #expect(!moved.isStalled(now: start.addingTimeInterval(threshold)))
    }

    @Test("权限横幅在没有受影响模块时不输出空的模块名")
    func permissionBannerSubtitleHandlesEmptyModules() {
        #expect(ScanSummaryView.permissionSubtitle(affectedModuleNames: []) == "扫描结果可能不完整")
        #expect(
            ScanSummaryView.permissionSubtitle(affectedModuleNames: ["Xcode", "应用缓存"])
                == "扫描结果可能不完整，Xcode、应用缓存 模块受影响"
        )
    }

    @Test("过滤阶段取消后不写回结果")
    func cancelDuringFilterDropsResults() async {
        let gate = FilteringGate(blockOnlyFirst: false)
        let viewModel = ScanViewModel(exclusions: gate, scanOverride: {
            [Self.scanResult(path: "/scan-one")]
        })
        viewModel.selectedModuleIDs = []

        viewModel.startScan()
        await waitUntil { await gate.isBlocked() }
        viewModel.cancel()
        await gate.release()
        await waitUntil { await gate.passes() >= 1 }
        try? await Task.sleep(nanoseconds: 100_000_000)

        #expect(viewModel.phase == .idle)
        #expect(viewModel.results.isEmpty)
    }

    @Test("过滤阶段开始的下一次扫描不会被旧结果覆盖")
    func staleFilterDoesNotOverwriteNewerScan() async {
        let gate = FilteringGate(blockOnlyFirst: true)
        let paths = ScanPaths(["/first", "/second"])
        let viewModel = ScanViewModel(exclusions: gate, scanOverride: {
            [Self.scanResult(path: paths.next())]
        })
        viewModel.selectedModuleIDs = []

        viewModel.startScan()
        await waitUntil { await gate.isBlocked() }
        viewModel.startScan()
        await waitUntil {
            viewModel.results.flatMap(\.items).map(\.path) == ["/second"]
        }
        await gate.release()
        await waitUntil { await gate.passes() >= 1 }
        try? await Task.sleep(nanoseconds: 100_000_000)

        #expect(viewModel.results.flatMap(\.items).map(\.path) == ["/second"])
        #expect(viewModel.phase == .done)
    }

    private func waitForFailure(_ viewModel: ScanViewModel) async {
        for _ in 0..<200 {
            if case .failed = viewModel.phase { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func waitUntil(
        _ condition: @MainActor () async -> Bool,
        attempts: Int = 200
    ) async {
        for _ in 0..<attempts {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private static func scanResult(path: String) -> ScanResult {
        ScanResult(
            module: .applicationCaches,
            items: [
                CleanableItem(
                    path: path,
                    displayName: path,
                    size: 10,
                    category: .applicationCaches
                )
            ]
        )
    }
}

private final class ScanPaths: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String]

    init(_ paths: [String]) {
        self.paths = paths
    }

    func next() -> String {
        lock.lock()
        defer { lock.unlock() }
        return paths.isEmpty ? "/extra" : paths.removeFirst()
    }
}

private actor FilteringGate: ExclusionManaging {
    private var pending: [CheckedContinuation<Void, Never>] = []
    private var blockedOnce = false
    private var passCount = 0
    private let blockOnlyFirst: Bool

    init(blockOnlyFirst: Bool) {
        self.blockOnlyFirst = blockOnlyFirst
    }

    func applyExclusions(
        to items: [CleanableItem],
        module: ModuleIdentifier
    ) async -> [CleanableItem] {
        let shouldBlock = !blockOnlyFirst || !blockedOnce
        if blockOnlyFirst {
            blockedOnce = true
        }
        if shouldBlock {
            await withCheckedContinuation { pending.append($0) }
        }
        passCount += 1
        return items
    }

    func isBlocked() -> Bool { !pending.isEmpty }

    func passes() -> Int { passCount }

    func release() {
        guard !pending.isEmpty else { return }
        pending.removeFirst().resume()
    }
}
