import Foundation
import MacCleanerCore

private enum BenchmarkSuite: String {
    case search
    case traversal
}

private enum BenchmarkArgumentError: Error, CustomStringConvertible {
    case invalidArguments
    case unknownSuite(String)

    var description: String {
        switch self {
        case .invalidArguments:
            return "用法: MacCleanerBenchmarks [--suite search|traversal]"
        case .unknownSuite(let value):
            return "未知 benchmark suite: \(value)"
        }
    }
}

private func requestedSuite(arguments: [String]) throws -> BenchmarkSuite {
    guard !arguments.isEmpty else { return .search }
    guard arguments.count == 2, arguments[0] == "--suite" else {
        throw BenchmarkArgumentError.invalidArguments
    }
    guard let suite = BenchmarkSuite(rawValue: arguments[1]) else {
        throw BenchmarkArgumentError.unknownSuite(arguments[1])
    }
    return suite
}

// MARK: - Search suite

private struct LcgRandom {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state >> 11
    }

    mutating func pick<T>(_ array: [T]) -> T {
        array[Int(next() % UInt64(array.count))]
    }

    mutating func int(_ upper: Int) -> Int {
        Int(next() % UInt64(upper))
    }
}

private let basenames = [
    "npm", "Cache", "DerivedData", "gradle", "Docker.raw", "photo",
    "报告", "缓存", "build", "node_modules", "backup", "日志",
]
private let dirs = ["Caches", "Developer", "Library", "Documents", "tmp", "Downloads", "构建", "应用"]
private let tagPool = ["cache", "developer-tool", "npm", "large-file", "log", "开发工具缓存", "应用缓存", "docker"]
private let aiSnippets = ["图像处理服务", "构建产物缓存", "system cache data", "可安全删除的临时文件", nil, nil]
private let risks: [AIRiskLevel?] = [.low, .medium, .high, .unknown, nil, nil]
private let recommendations: [AIRecommendation?] = [.delete, .inspect, .keep, .unknown, nil, nil]
private let confidences: [AIConfidence?] = [.low, .medium, .high, nil]
private let statuses: [AssessmentStatus] = AssessmentStatus.allCases
private let modules: [ModuleIdentifier?] = ModuleIdentifier.allCases.map { $0 as ModuleIdentifier? } + [nil]

private func makeDocuments(count: Int, seed: UInt64) -> [SearchDocument] {
    var rng = LcgRandom(seed: seed)
    return (0..<count).map { index in
        let basename = rng.pick(basenames) + (rng.int(4) == 0 ? "\(index)" : "")
        let path = "/\(rng.pick(dirs))/\(rng.pick(dirs))/\(basename)"
        let tags = (0...rng.int(3)).map { _ in rng.pick(tagPool) }
        return SearchDocument(
            id: "doc-\(index)",
            basename: basename,
            path: path,
            tags: tags,
            bundleIdentifier: rng.int(5) == 0 ? "com.example.\(rng.int(1_000))" : nil,
            aiText: rng.pick(aiSnippets),
            module: rng.pick(modules),
            allocatedSize: Int64(rng.next() % 10_000_000_000),
            risk: rng.pick(risks),
            recommendation: rng.pick(recommendations),
            confidence: rng.pick(confidences),
            assessmentStatus: rng.pick(statuses)
        )
    }
}

private let searchQueries = [
    "npm", "cache", "构建", "缓存", "docker", "photo", "DerivedData",
    "报告", "log", "backup", "图像处理", "system cache", "build 产物",
    "开发 缓存", "Library", "gradle", "临时文件", "node", "raw", "不存在的词xyz",
]

private func runSearchBenchmark() -> Int32 {
    let documents = makeDocuments(count: 10_000, seed: 42)
    let engine = ResultSearchEngine(documents: documents)

    for _ in 0..<5 {
        for query in searchQueries {
            _ = engine.search(.init(text: query))
        }
    }

    var durations: [Double] = []
    var firstRun: [[String]] = []
    var stableOrder = true

    for round in 0..<2 {
        var roundResults: [[String]] = []
        for query in searchQueries {
            let start = ContinuousClock.now
            let results = engine.search(.init(text: query))
            let elapsed = ContinuousClock.now - start
            if round == 1 {
                durations.append(Double(elapsed.components.attoseconds) / 1e15)
            }
            roundResults.append(results.map(\.id))
        }
        if round == 0 {
            firstRun = roundResults
        } else if roundResults != firstRun {
            stableOrder = false
        }
    }

    durations.sort()
    func percentile(_ p: Double) -> Double {
        guard !durations.isEmpty else { return 0 }
        let index = min(durations.count - 1, Int((p * Double(durations.count)).rounded(.up)) - 1)
        return durations[max(0, index)]
    }

    let p50 = percentile(0.50)
    let p95 = percentile(0.95)
    print(
        "{\"documents\":\(documents.count),\"queries\":\(searchQueries.count),"
            + "\"p50_ms\":\(format(p50)),\"p95_ms\":\(format(p95)),"
            + "\"stable_order\":\(stableOrder)}"
    )
    return p95 <= 100 && stableOrder ? 0 : 1
}

// MARK: - Traversal suite

private struct TraversalFixture {
    let root: URL
    let roots: [String]
    let repeatedPaths: [String]

    static func make() throws -> Self {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-cleaner-traversal-benchmark-\(UUID().uuidString)", isDirectory: true)
        let caches = root.appendingPathComponent("Caches", isDirectory: true)
        let logs = root.appendingPathComponent("Logs", isDirectory: true)
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)

        for index in 0..<64 {
            let cacheDirectory = caches.appendingPathComponent("app-\(index % 8)", isDirectory: true)
            let logDirectory = logs.appendingPathComponent("app-\(index % 8)", isDirectory: true)
            try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
            try Data(repeating: UInt8(index), count: 4_096 + index).write(
                to: cacheDirectory.appendingPathComponent("cache-\(index).bin")
            )
            try Data(repeating: UInt8(index), count: 2_048 + index).write(
                to: logDirectory.appendingPathComponent("log-\(index).bin")
            )
        }

        let roots = [caches.path, logs.path]
        return Self(
            root: root,
            roots: roots,
            repeatedPaths: (0..<8).flatMap { _ in roots }
        )
    }
}

private func measureLegacy(paths: [String], scanner: DiskScanner) async -> [Int64] {
    await withTaskGroup(of: (Int, Int64).self) { group in
        for (index, path) in paths.enumerated() {
            group.addTask {
                (index, await scanner.directorySizeAsync(at: path))
            }
        }
        var results = Array(repeating: Int64(0), count: paths.count)
        for await (index, size) in group {
            results[index] = size
        }
        return results
    }
}

private func measureShared(paths: [String], store: TraversalSnapshotStore) async throws -> [Int64] {
    try await withThrowingTaskGroup(of: (Int, Int64).self) { group in
        for (index, path) in paths.enumerated() {
            group.addTask {
                let size = try await store.measurement(at: path)?.allocatedBytes ?? 0
                return (index, size)
            }
        }
        var results = Array(repeating: Int64(0), count: paths.count)
        for try await (index, size) in group {
            results[index] = size
        }
        return results
    }
}

private func cancellationDrainsExecutor() async -> FileTraversalDiagnostics {
    let executor = FileTraversalExecutor(maxConcurrentJobs: 2)
    let task = Task {
        try await executor.run { token in
            while !token.isCancelled {
                usleep(1_000)
            }
            try token.checkCancellation()
        }
    }
    while executor.diagnostics.totalStartedJobs == 0 {
        await Task.yield()
    }
    task.cancel()
    _ = try? await task.value
    return executor.diagnostics
}

private func runTraversalBenchmark() async -> Int32 {
    do {
        let fixture = try TraversalFixture.make()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let legacyExecutor = FileTraversalExecutor(maxConcurrentJobs: 2)
        let legacySizes = await measureLegacy(
            paths: fixture.repeatedPaths,
            scanner: DiskScanner(executor: legacyExecutor)
        )

        let sharedExecutor = FileTraversalExecutor(maxConcurrentJobs: 2)
        let sharedStore = TraversalSnapshotStore(
            roots: fixture.roots,
            executor: sharedExecutor
        )
        let sharedSizes = try await measureShared(
            paths: fixture.repeatedPaths,
            store: sharedStore
        )

        let legacy = legacyExecutor.diagnostics
        let shared = sharedExecutor.diagnostics
        let cancellation = await cancellationDrainsExecutor()
        let stableSizes = legacySizes == sharedSizes
        let reduction = legacy.totalStartedJobs == 0
            ? 0
            : 1 - Double(shared.totalStartedJobs) / Double(legacy.totalStartedJobs)
        let peak = max(
            legacy.peakConcurrentJobs,
            shared.peakConcurrentJobs,
            cancellation.peakConcurrentJobs
        )
        let cancellationDrained = cancellation.activeJobs == 0 && cancellation.pendingJobs == 0
        let expectedEntryCounts = legacy.totalStartedJobs == fixture.repeatedPaths.count
            && shared.totalStartedJobs == fixture.roots.count
            && legacy.totalStartedJobs > 0
            && shared.totalStartedJobs > 0
        let positiveMeasurements = !legacySizes.isEmpty
            && legacySizes.allSatisfy { $0 > 0 }
            && sharedSizes.allSatisfy { $0 > 0 }

        print(
            "{\"suite\":\"traversal\","
                + "\"legacy_fts_entries\":\(legacy.totalStartedJobs),"
                + "\"shared_fts_entries\":\(shared.totalStartedJobs),"
                + "\"entry_reduction\":\(format(reduction)),"
                + "\"peak_concurrency\":\(peak),"
                + "\"stable_sizes\":\(stableSizes)}"
        )

        let passed = stableSizes
            && expectedEntryCounts
            && positiveMeasurements
            && peak <= 2
            && reduction >= 0.5
            && shared.totalStartedJobs <= legacy.totalStartedJobs / 2
            && cancellationDrained
        return passed ? 0 : 1
    } catch {
        fputs("traversal benchmark 失败: \(error)\n", stderr)
        return 1
    }
}

private func format(_ value: Double) -> String {
    String(format: "%.3f", value)
}

let exitCode: Int32
do {
    switch try requestedSuite(arguments: Array(CommandLine.arguments.dropFirst())) {
    case .search:
        exitCode = runSearchBenchmark()
    case .traversal:
        exitCode = await runTraversalBenchmark()
    }
} catch {
    fputs("\(error)\n", stderr)
    exitCode = 2
}

if exitCode != 0 {
    exit(exitCode)
}
