import Darwin
import Foundation
import Testing
@testable import MacCleanerCore

@Suite(.serialized)
struct FileTraversalExecutorTests {
    @Test func limitsRunningJobsToTwo() async throws {
        let executor = FileTraversalExecutor(maxConcurrentJobs: 2)
        let probe = TraversalThreadProbe()

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    let callerThreadID = currentThreadID()
                    _ = try? await executor.run { token in
                        probe.enter(
                            callerThreadID: callerThreadID,
                            operationThreadID: currentThreadID(),
                            isOnWorkerQueue: executor.isExecutingOnWorkerQueue
                        )
                        defer { probe.exit() }
                        while !token.isCancelled && !probe.mayFinish {
                            usleep(1_000)
                        }
                        return 0
                    }
                }
            }
            await probe.waitUntilPeakIsTwo()
            probe.allowFinish()
        }

        #expect(probe.peak == 2)
        #expect(probe.threadPairs.count == 8)
        #expect(probe.threadPairs.allSatisfy { $0.caller != 0 && $0.operation != 0 })
        #expect(probe.allOperationsRanOnWorkerQueue)
    }

    @Test func cancellingQueuedJobNeverStartsOperation() async throws {
        let executor = FileTraversalExecutor(maxConcurrentJobs: 2)
        let blockers = TraversalBlockers()
        let operationStarted = LockedFlag()

        let first = Task {
            try await executor.run { token in
                blockers.enter()
                defer { blockers.exit() }
                while !token.isCancelled && !blockers.mayFinish {
                    usleep(1_000)
                }
            }
        }
        let second = Task {
            try await executor.run { token in
                blockers.enter()
                defer { blockers.exit() }
                while !token.isCancelled && !blockers.mayFinish {
                    usleep(1_000)
                }
            }
        }
        await blockers.waitUntilRunningCountIsTwo()

        let queued = Task {
            try await executor.run { _ in
                operationStarted.set()
                return 0
            }
        }
        while executor.pendingJobCount == 0 {
            await Task.yield()
        }

        queued.cancel()
        await #expect(throws: CancellationError.self) {
            try await queued.value
        }
        #expect(operationStarted.value == false)

        blockers.allowFinish()
        _ = try await (first.value, second.value)
    }

    @Test func cancellingRunningJobSetsToken() async throws {
        let executor = FileTraversalExecutor(maxConcurrentJobs: 1)
        let operationStarted = LockedFlag()
        let cancellationObserved = LockedFlag()

        let job = Task {
            try await executor.run { token in
                operationStarted.set()
                while !token.isCancelled {
                    usleep(1_000)
                }
                cancellationObserved.set()
                return 0
            }
        }
        while !operationStarted.value {
            await Task.yield()
        }

        job.cancel()
        _ = try await job.value

        #expect(cancellationObserved.value)
        #expect(executor.activeJobCount == 0)
    }
}

private struct ThreadPair: Sendable {
    let caller: UInt64
    let operation: UInt64
}

private final class TraversalThreadProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var currentValue = 0
    private var peakValue = 0
    private var mayFinishValue = false
    private var threadPairsValue: [ThreadPair] = []
    private var allOperationsRanOnWorkerQueueValue = true

    var peak: Int {
        lock.withLock { peakValue }
    }

    var mayFinish: Bool {
        lock.withLock { mayFinishValue }
    }

    var threadPairs: [ThreadPair] {
        lock.withLock { threadPairsValue }
    }

    var allOperationsRanOnWorkerQueue: Bool {
        lock.withLock { allOperationsRanOnWorkerQueueValue }
    }

    func enter(
        callerThreadID: UInt64,
        operationThreadID: UInt64,
        isOnWorkerQueue: Bool
    ) {
        lock.withLock {
            currentValue += 1
            peakValue = max(peakValue, currentValue)
            allOperationsRanOnWorkerQueueValue =
                allOperationsRanOnWorkerQueueValue && isOnWorkerQueue
            threadPairsValue.append(
                ThreadPair(caller: callerThreadID, operation: operationThreadID)
            )
        }
    }

    func exit() {
        lock.withLock {
            currentValue -= 1
        }
    }

    func waitUntilPeakIsTwo() async {
        while peak < 2 {
            await Task.yield()
        }
    }

    func allowFinish() {
        lock.withLock {
            mayFinishValue = true
        }
    }
}

private final class TraversalBlockers: @unchecked Sendable {
    private let lock = NSLock()
    private var runningCount = 0
    private var mayFinishValue = false

    var mayFinish: Bool {
        lock.withLock { mayFinishValue }
    }

    func enter() {
        lock.withLock {
            runningCount += 1
        }
    }

    func exit() {
        lock.withLock {
            runningCount -= 1
        }
    }

    func waitUntilRunningCountIsTwo() async {
        while lock.withLock({ runningCount }) < 2 {
            await Task.yield()
        }
    }

    func allowFinish() {
        lock.withLock {
            mayFinishValue = true
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue = false

    var value: Bool {
        lock.withLock { storedValue }
    }

    func set() {
        lock.withLock {
            storedValue = true
        }
    }
}

private func currentThreadID() -> UInt64 {
    var identifier: UInt64 = 0
    pthread_threadid_np(nil, &identifier)
    return identifier
}
