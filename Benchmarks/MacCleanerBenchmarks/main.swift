import Foundation
import MacCleanerCore

private enum BenchmarkSuite: String {
    case search
    case traversal
    case applications
}

private enum BenchmarkArgumentError: Error, CustomStringConvertible {
    case invalidArguments
    case unknownSuite(String)

    var description: String {
        switch self {
        case .invalidArguments:
            return "用法: MacCleanerBenchmarks [--suite search|traversal|applications]"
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

// MARK: - Applications suite

private struct ApplicationsFixture {
    let root: URL
    let applicationsRoot: URL
    let residualRoots: [ApplicationAssociationRoot: URL]
    let residualEntries: [String: [ResidualDirectoryEntry]]
    let plistData: [String: Data]
    let expectedResidualPaths: Set<String>
    let expectedUnknownPaths: Set<String>

    static func make(seed: UInt64) throws -> Self {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-cleaner-applications-benchmark-\(UUID().uuidString)", isDirectory: true)
        let applicationsRoot = root.appendingPathComponent("Applications", isDirectory: true)
        let residualRoot = root.appendingPathComponent("Residuals", isDirectory: true)
        try FileManager.default.createDirectory(at: applicationsRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: residualRoot, withIntermediateDirectories: true)

        let residualRoots = Dictionary(uniqueKeysWithValues: ApplicationAssociationRoot.allCases.map {
            ($0, residualRoot.appendingPathComponent($0.rawValue, isDirectory: true))
        })
        for url in residualRoots.values {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }

        for index in 0..<200 {
            try makeApplication(index: index, root: applicationsRoot)
        }

        var expectedPaths: Set<String> = []
        var unknownPaths: Set<String> = []
        var residualEntries = Dictionary(
            uniqueKeysWithValues: residualRoots.values.map { ($0.path, [ResidualDirectoryEntry]()) }
        )
        var plistData: [String: Data] = [:]
        for index in 0..<37 {
            let url = residualRoots[.containers]!
                .appendingPathComponent(bundleIdentifier(index), isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data(repeating: UInt8(index), count: 64 + index).write(
                to: url.appendingPathComponent("payload.bin")
            )
            residualEntries[residualRoots[.containers]!.path, default: []].append(
                ResidualDirectoryEntry(path: url.path, name: url.lastPathComponent, isDirectory: true)
            )
            expectedPaths.insert(url.path)
        }

        for index in 0..<250 {
            let associationRoot: ApplicationAssociationRoot = index.isMultiple(of: 2)
                ? .launchAgents
                : .launchDaemons
            let url = residualRoots[associationRoot]!
                .appendingPathComponent(String(format: "launch-%03d.plist", index))
            let label = index < 200 ? bundleIdentifier(index) : "org.unknown.launch\(index)"
            let data = try PropertyListSerialization.data(
                fromPropertyList: ["Label": label],
                format: .xml,
                options: 0
            )
            residualEntries[residualRoots[associationRoot]!.path, default: []].append(
                ResidualDirectoryEntry(path: url.path, name: url.lastPathComponent, isDirectory: false)
            )
            plistData[url.path] = data
            expectedPaths.insert(url.path)
            if index >= 200 { unknownPaths.insert(url.path) }
        }

        let nonLaunchRoots = ApplicationAssociationRoot.allCases.filter {
            $0 != .launchAgents && $0 != .launchDaemons
        }
        var random = LcgRandom(seed: seed)
        for index in 287..<5_000 {
            let associationRoot = nonLaunchRoots[random.int(nonLaunchRoots.count)]
            let name = String(
                format: "unknown%016llx%04d",
                random.next(),
                index
            )
            let url = residualRoots[associationRoot]!.appendingPathComponent(name)
            _ = random.next()
            residualEntries[residualRoots[associationRoot]!.path, default: []].append(
                ResidualDirectoryEntry(path: url.path, name: url.lastPathComponent, isDirectory: false)
            )
            expectedPaths.insert(url.path)
            unknownPaths.insert(url.path)
        }

        return Self(
            root: root,
            applicationsRoot: applicationsRoot,
            residualRoots: residualRoots,
            residualEntries: residualEntries,
            plistData: plistData,
            expectedResidualPaths: expectedPaths,
            expectedUnknownPaths: unknownPaths
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    private static func makeApplication(index: Int, root: URL) throws {
        let name = String(format: "Benchmark-%03d", index)
        let contents = root
            .appendingPathComponent("\(name).app", isDirectory: true)
            .appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(
            fromPropertyList: [
                "CFBundleIdentifier": bundleIdentifier(index),
                "CFBundleDisplayName": name,
                "CFBundleShortVersionString": "1.0",
            ],
            format: .xml,
            options: 0
        )
        try data.write(to: contents.appendingPathComponent("Info.plist"))
    }

    private static func bundleIdentifier(_ index: Int) -> String {
        String(format: "com.benchmark.app%03d", index)
    }
}

private struct FixedApplicationsSizeProvider: ApplicationBundleSizeProviding {
    func physicalSize(at appURL: URL) -> Int64? {
        4_096
    }
}

private final class ApplicationsBenchmarkFileSystem: ResidualDiscoveryFileSystem, @unchecked Sendable {
    private let lock = NSLock()
    private let entries: [String: [ResidualDirectoryEntry]]
    private let plistData: [String: Data]
    private var enumerationCount = 0
    private var dataReadCount = 0

    init(entries: [String: [ResidualDirectoryEntry]], plistData: [String: Data]) {
        self.entries = entries
        self.plistData = plistData
    }

    var totalEnumerationCount: Int { lock.withLock { enumerationCount } }
    var totalDataReadCount: Int { lock.withLock { dataReadCount } }

    func directoryEntries(at path: String) throws -> [ResidualDirectoryEntry] {
        lock.withLock { enumerationCount += 1 }
        return entries[path] ?? []
    }

    func entry(at path: String) throws -> ResidualDirectoryEntry? {
        nil
    }

    func data(at path: String) -> Data? {
        lock.withLock { dataReadCount += 1 }
        return plistData[path]
    }

    func rootSignature(at path: String) -> ResidualRootSignature {
        ResidualRootSignature(
            path: path,
            exists: true,
            modificationNanoseconds: 1,
            device: 1,
            inode: 1
        )
    }
}

private struct ApplicationsBenchmarkMeasurementProvider: ResidualPathMeasurementProviding {
    let executor: FileTraversalExecutor

    func measurements(
        for facts: [ResidualCandidateFact],
        plannedRoots: [String]
    ) async -> ResidualMeasurementBatch {
        let store = TraversalSnapshotStore(roots: plannedRoots, executor: executor)
        let identityProvider = POSIXFileIdentityProvider()
        var measurements: [String: ResidualPathMeasurement] = [:]
        for fact in facts {
            if fact.isDirectory,
               let measurement = try? await store.measurement(at: fact.path) {
                measurements[fact.path] = ResidualPathMeasurement(
                    allocatedBytes: measurement.allocatedBytes,
                    fileIdentity: try? identityProvider.identity(at: fact.path),
                    completed: measurement.completed
                )
            } else {
                measurements[fact.path] = ResidualPathMeasurement(
                    allocatedBytes: 4_096,
                    fileIdentity: nil,
                    completed: true
                )
            }
        }
        return ResidualMeasurementBatch(measurements: measurements)
    }
}

private final class FirstApplicationClock: @unchecked Sendable {
    private let lock = NSLock()
    private let startedNanoseconds: UInt64
    private var elapsedMilliseconds: Double?

    init(startedNanoseconds: UInt64) {
        self.startedNanoseconds = startedNanoseconds
    }

    func record() {
        lock.withLock {
            guard elapsedMilliseconds == nil else { return }
            elapsedMilliseconds = milliseconds(since: startedNanoseconds)
        }
    }

    var value: Double? {
        lock.withLock { elapsedMilliseconds }
    }
}

private struct ApplicationsScanRun {
    let catalog: InstalledApplicationCatalog
    let residuals: ResidualDiscoverySnapshot
    let firstApplicationMilliseconds: Double
    let completeMilliseconds: Double
    let ftsEntries: Int
    let executor: FileTraversalExecutor
    let fileSystem: ApplicationsBenchmarkFileSystem
}

private func scanApplicationsFixture(_ fixture: ApplicationsFixture) async throws -> ApplicationsScanRun {
    let started = DispatchTime.now().uptimeNanoseconds
    let firstApplicationClock = FirstApplicationClock(startedNanoseconds: started)
    let catalog = try await ApplicationCatalogStore(
        roots: [fixture.applicationsRoot.path],
        sizeProvider: FixedApplicationsSizeProvider()
    ).catalog { _ in
        firstApplicationClock.record()
    }
    let rules = ApplicationAssociationRuleStore(
        data: Data(#"{"version":1,"applications":[]}"#.utf8),
        rootURLs: fixture.residualRoots
    )
    let executor = FileTraversalExecutor(maxConcurrentJobs: 2)
    let fileSystem = ApplicationsBenchmarkFileSystem(
        entries: fixture.residualEntries,
        plistData: fixture.plistData
    )
    let residuals = try await ResidualDiscoverySnapshotBuilder(
        rootURLs: fixture.residualRoots,
        fileSystem: fileSystem,
        ruleStore: rules,
        measurementProvider: ApplicationsBenchmarkMeasurementProvider(executor: executor),
        now: { Date(timeIntervalSince1970: 1_700_000_000) }
    ).build(catalog: catalog)
    let complete = milliseconds(since: started)
    return ApplicationsScanRun(
        catalog: catalog,
        residuals: residuals,
        firstApplicationMilliseconds: firstApplicationClock.value ?? complete,
        completeMilliseconds: complete,
        ftsEntries: executor.diagnostics.totalStartedJobs,
        executor: executor,
        fileSystem: fileSystem
    )
}

private func stableApplicationsSignature(_ run: ApplicationsScanRun) -> [String] {
    let applications = run.catalog.applications.map {
        "app|\($0.catalogKey.bundleIdentifier)|\($0.catalogKey.canonicalPath)|\($0.bundleSize)"
    }
    let facts = run.residuals.candidateFacts.map {
        "fact|\($0.root.rawValue)|\($0.path)|\($0.depth.rawValue)|\($0.launchPlistState.rawValue)"
    }
    let residuals = run.catalog.applications.flatMap { application in
        run.residuals.residuals(for: application).groups.flatMap { group in
            group.items.map {
                "residual|\(application.catalogKey.bundleIdentifier)|\(group.id)|\($0.path)|\($0.ownership.rawValue)"
            }
        }
    }
    return applications + facts + residuals
}

private func runApplicationsBenchmark() async -> Int32 {
    do {
        let fixture = try ApplicationsFixture.make(seed: 0xA11C_A710)
        defer { fixture.remove() }

        let first = try await scanApplicationsFixture(fixture)
        let rootEnumerations = first.fileSystem.totalEnumerationCount
        let launchPlistReads = first.fileSystem.totalDataReadCount
        let candidatePaths = Set(first.residuals.candidateFacts.map(\.path))
        let rootEnumerationsBeforeSwitches = first.fileSystem.totalEnumerationCount
        let plistReadsBeforeSwitches = first.fileSystem.totalDataReadCount
        let ftsBeforeSwitches = first.executor.diagnostics.totalStartedJobs
        var switchDurations: [Double] = []
        var firstSwitchResults: [[String]] = []
        switchDurations.reserveCapacity(first.catalog.applications.count)
        firstSwitchResults.reserveCapacity(first.catalog.applications.count)
        for application in first.catalog.applications {
            let started = DispatchTime.now().uptimeNanoseconds
            let paths = first.residuals.residuals(for: application).groups
                .flatMap(\.items)
                .map(\.path)
                .sorted()
            switchDurations.append(milliseconds(since: started))
            firstSwitchResults.append(paths)
        }
        let rootEnumerationsAfterSwitches = first.fileSystem.totalEnumerationCount
        let plistReadsAfterSwitches = first.fileSystem.totalDataReadCount
        let ftsAfterSwitches = first.executor.diagnostics.totalStartedJobs

        let second = try await scanApplicationsFixture(fixture)
        let secondSwitchResults = second.catalog.applications.map { application in
            second.residuals.residuals(for: application).groups
                .flatMap(\.items)
                .map(\.path)
                .sorted()
        }
        switchDurations.sort()
        let switchP95 = percentile(0.95, values: switchDurations)
        let stableResults = stableApplicationsSignature(first) == stableApplicationsSignature(second)
            && firstSwitchResults == secondSwitchResults

        print(
            "{\"suite\":\"applications\","
                + "\"apps\":\(first.catalog.applications.count),"
                + "\"residual_entries\":\(first.residuals.candidateFacts.count),"
                + "\"first_app_ms\":\(format(first.firstApplicationMilliseconds)),"
                + "\"complete_ms\":\(format(first.completeMilliseconds)),"
                + "\"switch_p95_ms\":\(format(switchP95)),"
                + "\"root_enumerations\":\(rootEnumerations),"
                + "\"launch_plist_reads\":\(launchPlistReads),"
                + "\"fts_entries\":\(first.ftsEntries),"
                + "\"stable_results\":\(stableResults)}"
        )

        let fixedBenchmark = ProcessInfo.processInfo.environment["MAC_CLEANER_FIXED_BENCHMARK"] == "1"
        let timingPassed = !fixedBenchmark
            || (first.firstApplicationMilliseconds <= 200
                && first.completeMilliseconds <= 2_000
                && switchP95 <= 16)
        let countsPassed = first.catalog.applications.count == 200
            && first.residuals.residualsByApplicationKey.count == 200
            && first.residuals.candidateFacts.count == 5_000
            && candidatePaths == fixture.expectedResidualPaths
            && fixture.expectedUnknownPaths.isSubset(of: candidatePaths)
            && rootEnumerations == ApplicationAssociationRoot.allCases.count
            && first.residuals.enumerationMetrics.rootEnumerationCounts.values.allSatisfy { $0 == 1 }
            && launchPlistReads == 250
            && first.ftsEntries == first.residuals.enumerationMetrics.plannedTraversalRootCount
            && first.ftsEntries == 37
            && rootEnumerationsAfterSwitches == rootEnumerationsBeforeSwitches
            && plistReadsAfterSwitches == plistReadsBeforeSwitches
            && ftsAfterSwitches == ftsBeforeSwitches
        return stableResults && countsPassed && timingPassed ? 0 : 1
    } catch {
        fputs("applications benchmark 失败: \(error)\n", stderr)
        return 1
    }
}

private func milliseconds(since startedNanoseconds: UInt64) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - startedNanoseconds) / 1_000_000
}

private func percentile(_ p: Double, values: [Double]) -> Double {
    guard !values.isEmpty else { return 0 }
    let index = min(values.count - 1, Int((p * Double(values.count)).rounded(.up)) - 1)
    return values[max(0, index)]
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
    case .applications:
        exitCode = await runApplicationsBenchmark()
    }
} catch {
    fputs("\(error)\n", stderr)
    exitCode = 2
}

if exitCode != 0 {
    exit(exitCode)
}
