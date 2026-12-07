import Foundation
import MacCleanerCore

private enum BenchmarkSuite: String {
    case search
    case traversal
    case applications
    case syntheticTree = "synthetic-tree"
}

private enum BenchmarkArgumentError: Error, CustomStringConvertible {
    case invalidArguments
    case unknownSuite(String)

    var description: String {
        switch self {
        case .invalidArguments:
            return "用法: MacCleanerBenchmarks [--suite search|traversal|applications|synthetic-tree ...]"
        case .unknownSuite(let value):
            return "未知 benchmark suite: \(value)"
        }
    }
}

private func requestedSuite(arguments: [String]) throws -> BenchmarkSuite {
    guard !arguments.isEmpty else { return .search }
    guard arguments.count >= 2, arguments[0] == "--suite" else {
        throw BenchmarkArgumentError.invalidArguments
    }
    guard let suite = BenchmarkSuite(rawValue: arguments[1]) else {
        throw BenchmarkArgumentError.unknownSuite(arguments[1])
    }
    // 只有 synthetic-tree 接受额外参数（模式、根目录、并发度）
    guard arguments.count == 2 || suite == .syntheticTree else {
        throw BenchmarkArgumentError.invalidArguments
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

private func makeUpdatedDocuments(_ documents: ArraySlice<SearchDocument>) -> [SearchDocument] {
    documents.enumerated().map { offset, document in
        SearchDocument(
            id: document.id,
            basename: document.basename,
            path: document.path,
            tags: document.tags,
            bundleIdentifier: document.bundleIdentifier,
            aiText: "benchmark-updated-ai-\(offset) 可安全删除的临时文件",
            module: document.module,
            allocatedSize: document.allocatedSize,
            risk: .low,
            recommendation: .delete,
            confidence: .high,
            assessmentStatus: .fresh
        )
    }
}

private func runSearchBenchmark() async -> Int32 {
    let index = ResultSearchIndex()
    let buildStarted = DispatchTime.now().uptimeNanoseconds
    let documents = makeDocuments(count: 10_000, seed: 42)
    await index.beginFullBuild(generation: 1)
    let fullBuildAccepted = await index.replaceAll(documents, generation: 1)
    let buildMilliseconds = milliseconds(since: buildStarted)

    let upsertStarted = DispatchTime.now().uptimeNanoseconds
    let updateIDs = documents.prefix(1_000).map(\.id)
    let tokens = await index.beginIncrementalUpdate(ids: updateIDs)
    let updatedDocuments = makeUpdatedDocuments(documents.prefix(1_000))
    let updates = updatedDocuments.compactMap { document in
        tokens[document.id].map {
            ResultSearchIndex.IncrementalUpdate(document: document, token: $0)
        }
    }
    let upsertResult = await index.upsertIfCurrent(updates)
    let batchUpsertMilliseconds = milliseconds(since: upsertStarted)

    for _ in 0..<5 {
        for query in searchQueries {
            _ = await index.searchIDs(.init(text: query))
        }
    }

    let metricsBeforeMeasuredQueries = await index.metrics
    var durations: [Double] = []
    var firstRun: [[String]] = []
    var stableOrder = true

    for round in 0..<2 {
        var roundResults: [[String]] = []
        for query in searchQueries {
            let start = ContinuousClock.now
            let results = await index.searchIDs(.init(text: query))
            let elapsed = ContinuousClock.now - start
            if round == 1 {
                durations.append(
                    Double(elapsed.components.seconds) * 1_000
                        + Double(elapsed.components.attoseconds) / 1e15
                )
            }
            roundResults.append(results)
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
    let metricsAfterMeasuredQueries = await index.metrics
    let normalizationsDuringQueries = metricsAfterMeasuredQueries.documentNormalizationCount
        - metricsBeforeMeasuredQueries.documentNormalizationCount
    let queryCallsDuringMeasuredRounds = metricsAfterMeasuredQueries.queryCount
        - metricsBeforeMeasuredQueries.queryCount
    let acceptedUpsertDocuments = upsertResult.acceptedDocumentCount
    print(
        "{\"suite\":\"search\",\"documents\":\(documents.count),"
            + "\"queries\":\(searchQueries.count),"
            + "\"build_ms\":\(format(buildMilliseconds)),"
            + "\"batch_upsert_ms\":\(format(batchUpsertMilliseconds)),"
            + "\"p50_ms\":\(format(p50)),\"p95_ms\":\(format(p95)),"
            + "\"stable_order\":\(stableOrder),"
            + "\"full_builds\":\(metricsAfterMeasuredQueries.fullBuildCount),"
            + "\"batch_upserts\":\(metricsAfterMeasuredQueries.batchUpsertCount),"
            + "\"accepted_upsert_documents\":\(acceptedUpsertDocuments),"
            + "\"normalizations_during_queries\":\(normalizationsDuringQueries),"
            + "\"total_document_normalizations\":"
            + "\(metricsAfterMeasuredQueries.documentNormalizationCount),"
            + "\"query_calls_during_measured_rounds\":\(queryCallsDuringMeasuredRounds)}"
    )
    let structuralGatesPassed = fullBuildAccepted
        && documents.count == 10_000
        && searchQueries.count == 20
        && tokens.count == 1_000
        && updatedDocuments.count == 1_000
        && updates.count == 1_000
        && acceptedUpsertDocuments == 1_000
        && upsertResult.acceptedIDs == Set(updateIDs)
        && metricsAfterMeasuredQueries.fullBuildCount == 1
        && metricsAfterMeasuredQueries.batchUpsertCount == 1
        && metricsAfterMeasuredQueries.documentNormalizationCount == 11_000
        && normalizationsDuringQueries == 0
        && queryCallsDuringMeasuredRounds == 40
        && stableOrder
    return structuralGatesPassed && p95 <= 100 ? 0 : 1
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
    let expectedMeasuredDirectoryPaths: Set<String>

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
        var measuredDirectoryPaths: Set<String> = []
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
            measuredDirectoryPaths.insert(url.path)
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
            expectedUnknownPaths: unknownPaths,
            expectedMeasuredDirectoryPaths: measuredDirectoryPaths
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
    // Keep this field list structurally aligned with stableApplicationSignature in the Core contract.
    let applications = run.catalog.applications.map { app in
        applicationsSignatureLine("app", [
            app.catalogKey.bundleIdentifier,
            app.catalogKey.canonicalPath,
            app.name,
            app.executableName,
            app.bundleID,
            app.version,
            app.path,
            String(app.bundleSize),
            app.iconPath,
            app.vendorToken,
            app.productToken,
            applicationsIdentitySignature(app.fileIdentity),
        ])
    }
    let catalogDiagnostics = run.catalog.diagnostics.map {
        applicationsSignatureLine("catalog-diagnostic", [$0.path, $0.reason.rawValue, $0.detail])
    }.sorted()
    let rootSignatures = run.residuals.rootSignatures.map { root, signature in
        applicationsSignatureLine("root-signature", [
            root.rawValue,
            signature.path,
            String(signature.exists),
            String(signature.modificationNanoseconds),
            signature.device.map(String.init),
            signature.inode.map(String.init),
        ])
    }.sorted()
    let vendorSignatures = run.residuals.vendorSignatures.map { signature in
        applicationsSignatureLine("vendor-signature", [
            signature.path,
            String(signature.exists),
            String(signature.modificationNanoseconds),
            signature.device.map(String.init),
            signature.inode.map(String.init),
        ])
    }.sorted()
    let metrics = run.residuals.enumerationMetrics
    let metricValues = applicationsSignatureLine("metrics", [
        applicationsSignatureList(ApplicationAssociationRoot.allCases.map {
            applicationsSignatureLine(
                $0.rawValue,
                [String(metrics.rootEnumerationCounts[$0] ?? 0)]
            )
        }),
        applicationsSignatureList(ApplicationAssociationRoot.allCases.map {
            applicationsSignatureLine(
                $0.rawValue,
                [String(metrics.vendorEnumerationCounts[$0] ?? 0)]
            )
        }),
        String(metrics.launchPlistParseCount),
        String(metrics.launchAppPathLookupCount),
        String(metrics.candidateAssociationCount),
        String(metrics.plannedTraversalRootCount),
        String(metrics.rulePathProbeCount),
        String(metrics.physicalObjectAggregationCount),
        String(metrics.bootstrapSummaryItemScanCount),
        String(metrics.publicationItemAggregationCount),
    ])
    let facts = run.residuals.candidateFacts.map { fact in
        let launchMetadata = fact.launchMetadata.map {
            applicationsSignatureLine("launch", [
                $0.label,
                $0.program,
                applicationsSignatureList($0.programArguments),
            ])
        }
        return applicationsSignatureLine("fact", [
            fact.root.rawValue,
            fact.path,
            fact.name,
            String(fact.isDirectory),
            fact.depth.rawValue,
            fact.launchPlistState.rawValue,
            launchMetadata,
        ])
    }
    let residuals = run.catalog.applications.flatMap { application in
        let appResiduals = run.residuals.residuals(for: application)
        let appSummary = applicationsSignatureLine("app-residuals", [
            applicationsKeySignature(application.catalogKey),
            String(appResiduals.totalSize),
            String(appResiduals.reclaimableSize),
            String(appResiduals.totalItemCount),
        ])
        let groups = appResiduals.groups.flatMap { group -> [String] in
            let groupSummary = applicationsSignatureLine("group", [
                applicationsKeySignature(application.catalogKey),
                group.id,
                group.label,
                String(group.totalSize),
                String(group.reclaimableSize),
                String(group.items.count),
            ])
            let items = group.items.map { item in
                applicationsSignatureLine("item", [
                    applicationsKeySignature(application.catalogKey),
                    group.id,
                    item.path,
                    item.name,
                    String(item.size),
                    applicationsIdentitySignature(item.fileIdentity),
                    item.ownership.rawValue,
                    applicationsSignatureList(
                        item.associatedApplicationKeys.map(applicationsKeySignature).sorted()
                    ),
                    applicationsSignatureList(item.evidence.map {
                        applicationsSignatureLine("evidence", [$0.code, $0.detail])
                    }),
                ])
            }
            return [groupSummary] + items
        }
        return [appSummary] + groups
    }
    let diagnostics = run.residuals.diagnostics.map {
        applicationsSignatureLine("diagnostic", [$0.path, $0.reason.rawValue, $0.detail])
    }.sorted()
    return applications
        + catalogDiagnostics
        + rootSignatures
        + vendorSignatures
        + [metricValues]
        + facts
        + residuals
        + diagnostics
}

private func applicationsMeasurementsAreComplete(
    _ run: ApplicationsScanRun,
    expectedPaths: Set<String>
) -> Bool {
    let measuredItems = run.catalog.applications.flatMap {
        run.residuals.residuals(for: $0).groups.flatMap(\.items)
    }.filter { expectedPaths.contains($0.path) }
    return measuredItems.count == expectedPaths.count
        && Set(measuredItems.map(\.path)) == expectedPaths
        && measuredItems.allSatisfy {
            $0.size > 0
                && $0.fileIdentity != nil
                && !$0.evidence.contains { $0.code == "measurement.unavailable" }
        }
        && !run.residuals.diagnostics.contains { $0.reason == .measurementUnavailable }
}

private func applicationsWorkCountsAreExact(
    _ run: ApplicationsScanRun,
    fixture: ApplicationsFixture
) -> Bool {
    let executorDiagnostics = run.executor.diagnostics
    let candidatePaths = Set(run.residuals.candidateFacts.map(\.path))
    return run.catalog.applications.count == 200
        && run.residuals.residualsByApplicationKey.count == 200
        && run.residuals.candidateFacts.count == 5_000
        && candidatePaths == fixture.expectedResidualPaths
        && fixture.expectedUnknownPaths.isSubset(of: candidatePaths)
        && run.fileSystem.totalEnumerationCount == ApplicationAssociationRoot.allCases.count
        && run.residuals.enumerationMetrics.rootEnumerationCounts.count
            == ApplicationAssociationRoot.allCases.count
        && run.residuals.enumerationMetrics.rootEnumerationCounts.values.allSatisfy { $0 == 1 }
        && run.fileSystem.totalDataReadCount == 250
        && run.residuals.enumerationMetrics.launchPlistParseCount == 250
        && executorDiagnostics.totalStartedJobs
            == run.residuals.enumerationMetrics.plannedTraversalRootCount
        && executorDiagnostics.totalStartedJobs == 37
        && executorDiagnostics.activeJobs == 0
        && executorDiagnostics.pendingJobs == 0
        && applicationsMeasurementsAreComplete(
            run,
            expectedPaths: fixture.expectedMeasuredDirectoryPaths
        )
}

private func applicationsSignatureLine(_ kind: String, _ values: [String?]) -> String {
    ([applicationsSignatureField(kind)] + values.map(applicationsSignatureOptionalField))
        .joined(separator: "|")
}

private func applicationsSignatureList(_ values: [String]) -> String {
    values.map(applicationsSignatureField).joined()
}

private func applicationsSignatureField(_ value: String) -> String {
    "s\(value.utf8.count):\(value)"
}

private func applicationsSignatureOptionalField(_ value: String?) -> String {
    value.map(applicationsSignatureField) ?? "n"
}

private func applicationsKeySignature(_ key: ApplicationCatalogKey) -> String {
    applicationsSignatureLine("key", [key.bundleIdentifier, key.canonicalPath])
}

private func applicationsIdentitySignature(_ identity: FileIdentity?) -> String? {
    identity.map {
        applicationsSignatureLine(
            "identity",
            [String($0.device), String($0.inode), $0.kind.rawValue]
        )
    }
}

private func runApplicationsBenchmark() async -> Int32 {
    do {
        let fixture = try ApplicationsFixture.make(seed: 0xA11C_A710)
        defer { fixture.remove() }

        let first = try await scanApplicationsFixture(fixture)
        let rootEnumerations = first.fileSystem.totalEnumerationCount
        let launchPlistReads = first.fileSystem.totalDataReadCount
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
        let countsPassed = applicationsWorkCountsAreExact(first, fixture: fixture)
            && applicationsWorkCountsAreExact(second, fixture: fixture)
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
        exitCode = await runSearchBenchmark()
    case .traversal:
        exitCode = await runTraversalBenchmark()
    case .applications:
        exitCode = await runApplicationsBenchmark()
    case .syntheticTree:
        exitCode = await runSyntheticTreeBenchmark(arguments: Array(CommandLine.arguments.dropFirst(3)))
    }
} catch {
    fputs("\(error)\n", stderr)
    exitCode = 2
}

if exitCode != 0 {
    exit(exitCode)
}
