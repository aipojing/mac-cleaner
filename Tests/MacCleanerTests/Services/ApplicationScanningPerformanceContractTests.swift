import Darwin
import Foundation
import Testing
@testable import MacCleanerCore

@Suite("Applications scanning performance contract", .serialized)
struct ApplicationScanningPerformanceContractTests {
    @Test("残留路径使用确定的 UTF-8 严格弱序")
    func residualPathOrderingIsDeterministicAndBytewise() {
        let composed = "/应用/é"
        let decomposed = "/应用/e\u{301}"
        let paths = ["/应用/缓存", decomposed, "/A", composed, "/a"]
        let sorted = paths.sorted(by: ResidualStablePathOrdering.precedes)
        let expected = paths.sorted { lhs, rhs in
            lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
        }

        #expect(sorted == expected)
        #expect(!ResidualStablePathOrdering.precedes("/same", "/same"))
        #expect(
            ResidualStablePathOrdering.precedes(composed, decomposed)
                != ResidualStablePathOrdering.precedes(decomposed, composed)
        )
        for lhs in paths {
            for rhs in paths where ResidualStablePathOrdering.precedes(lhs, rhs) {
                #expect(!ResidualStablePathOrdering.precedes(rhs, lhs))
            }
        }
    }

    @Test("索引边界 materialization 原样保留路径 UTF-8 字节")
    func residualPathMaterializationPreservesBytes() {
        let paths = ["/ASCII/App", "/应用/缓存", "/应用/é", "/应用/e\u{301}"]

        for path in paths {
            let materialized = ResidualStablePathOrdering.materialized(path)
            #expect(Array(materialized.utf8) == Array(path.utf8))
            #expect(materialized == path)
        }
        #expect(
            Array(ResidualStablePathOrdering.materialized(paths[2]).utf8)
                != Array(ResidualStablePathOrdering.materialized(paths[3]).utf8)
        )
    }

    @Test("200 个应用与 5000 个残留以固定边界扫描，切换后不再访问文件系统")
    func fixedFixtureHasStableBoundedScanning() async throws {
        let fixture = try ApplicationPerformanceFixture.make(seed: 0xA11C_A710)
        defer { fixture.remove() }

        let first = try await scanApplicationPerformanceFixture(fixture)
        let enumerationsAfterScan = first.fileSystem.totalEnumerationCount
        let plistReadsAfterScan = first.fileSystem.totalDataReadCount
        let ftsEntriesAfterScan = first.executor.diagnostics.totalStartedJobs

        var switchedPaths: [[String]] = []
        switchedPaths.reserveCapacity(first.catalog.applications.count)
        for application in first.catalog.applications {
            switchedPaths.append(
                first.snapshot.residuals(for: application).groups
                    .flatMap(\.items)
                    .map(\.path)
                    .sorted()
            )
        }

        #expect(first.catalog.applications.count == 200)
        #expect(first.snapshot.candidateFacts.count == 5_000)
        #expect(Set(first.snapshot.candidateFacts.map(\.path)) == fixture.expectedResidualPaths)
        #expect(fixture.expectedUnknownPaths.isSubset(of: Set(first.snapshot.candidateFacts.map(\.path))))
        #expect(first.snapshot.residualsByApplicationKey.count == 200)
        #expect(first.snapshot.enumerationMetrics.rootEnumerationCounts.count == 14)
        #expect(first.snapshot.enumerationMetrics.rootEnumerationCounts.values.reduce(0, +) == 14)
        #expect(first.snapshot.enumerationMetrics.launchPlistParseCount == 250)
        #expect(first.fileSystem.totalEnumerationCount == enumerationsAfterScan)
        #expect(first.fileSystem.totalDataReadCount == plistReadsAfterScan)
        #expect(first.executor.diagnostics.totalStartedJobs == ftsEntriesAfterScan)
        #expect(ftsEntriesAfterScan == 37)
        #expect(switchedPaths.count == 200)

        let second = try await scanApplicationPerformanceFixture(fixture)
        #expect(stableApplicationSignature(first) == stableApplicationSignature(second))
    }
}

private struct ApplicationPerformanceScanResult {
    let catalog: InstalledApplicationCatalog
    let snapshot: ResidualDiscoverySnapshot
    let fileSystem: CountingApplicationPerformanceFileSystem
    let executor: FileTraversalExecutor
}

private func scanApplicationPerformanceFixture(
    _ fixture: ApplicationPerformanceFixture
) async throws -> ApplicationPerformanceScanResult {
    let catalog = try await ApplicationCatalogStore(
        roots: [fixture.applicationsRoot.path],
        sizeProvider: FixedApplicationPerformanceSizeProvider()
    ).catalog()
    let fileSystem = CountingApplicationPerformanceFileSystem()
    let executor = FileTraversalExecutor(maxConcurrentJobs: 2)
    let builder = ResidualDiscoverySnapshotBuilder(
        rootURLs: fixture.residualRoots,
        fileSystem: fileSystem,
        ruleStore: ApplicationAssociationRuleStore(
            data: Data(#"{"version":1,"applications":[]}"#.utf8),
            rootURLs: fixture.residualRoots
        ),
        measurementProvider: ApplicationPerformanceMeasurementProvider(executor: executor),
        now: { Date(timeIntervalSince1970: 1_700_000_000) }
    )
    let snapshot = try await builder.build(catalog: catalog)
    return ApplicationPerformanceScanResult(
        catalog: catalog,
        snapshot: snapshot,
        fileSystem: fileSystem,
        executor: executor
    )
}

private func stableApplicationSignature(
    _ result: ApplicationPerformanceScanResult
) -> [String] {
    let applications = result.catalog.applications.map {
        "app|\($0.catalogKey.bundleIdentifier)|\($0.catalogKey.canonicalPath)|\($0.bundleSize)"
    }
    let facts = result.snapshot.candidateFacts.map {
        "fact|\($0.root.rawValue)|\($0.path)|\($0.depth.rawValue)|\($0.launchPlistState.rawValue)"
    }
    let residuals = result.catalog.applications.flatMap { application in
        result.snapshot.residuals(for: application).groups.flatMap { group in
            group.items.map {
                "residual|\(application.catalogKey.bundleIdentifier)|\(group.id)|\($0.path)|\($0.ownership.rawValue)"
            }
        }
    }
    return applications + facts + residuals
}

private struct FixedApplicationPerformanceSizeProvider: ApplicationBundleSizeProviding {
    func physicalSize(at appURL: URL) -> Int64? {
        4_096
    }
}

private struct ApplicationPerformanceMeasurementProvider: ResidualPathMeasurementProviding {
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
                    fileIdentity: try? identityProvider.identity(at: fact.path),
                    completed: true
                )
            }
        }
        return ResidualMeasurementBatch(measurements: measurements)
    }
}

private final class CountingApplicationPerformanceFileSystem: ResidualDiscoveryFileSystem, @unchecked Sendable {
    private let lock = NSLock()
    private var enumerationCount = 0
    private var dataReadCount = 0

    var totalEnumerationCount: Int { lock.withLock { enumerationCount } }
    var totalDataReadCount: Int { lock.withLock { dataReadCount } }

    func directoryEntries(at path: String) throws -> [ResidualDirectoryEntry] {
        lock.withLock { enumerationCount += 1 }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        return try FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [],
            options: []
        ).compactMap { url in
            var value = stat()
            guard lstat(url.path, &value) == 0 else { return nil }
            return ResidualDirectoryEntry(
                path: url.path,
                name: url.lastPathComponent,
                isDirectory: value.st_mode & S_IFMT == S_IFDIR
            )
        }.sorted { $0.path < $1.path }
    }

    func entry(at path: String) throws -> ResidualDirectoryEntry? {
        var value = stat()
        guard lstat(path, &value) == 0 else { return nil }
        return ResidualDirectoryEntry(
            path: path,
            name: (path as NSString).lastPathComponent,
            isDirectory: value.st_mode & S_IFMT == S_IFDIR
        )
    }

    func data(at path: String) -> Data? {
        lock.withLock { dataReadCount += 1 }
        return FileManager.default.contents(atPath: path)
    }

    func rootSignature(at path: String) -> ResidualRootSignature {
        var value = stat()
        guard lstat(path, &value) == 0 else {
            return ResidualRootSignature(path: path, exists: false, modificationNanoseconds: 0)
        }
        return ResidualRootSignature(
            path: path,
            exists: true,
            modificationNanoseconds: Int64(value.st_mtimespec.tv_sec) * 1_000_000_000
                + Int64(value.st_mtimespec.tv_nsec),
            device: UInt64(value.st_dev),
            inode: UInt64(value.st_ino)
        )
    }
}

private struct ApplicationPerformanceFixture {
    let root: URL
    let applicationsRoot: URL
    let residualRoots: [ApplicationAssociationRoot: URL]
    let expectedResidualPaths: Set<String>
    let expectedUnknownPaths: Set<String>

    static func make(seed: UInt64) throws -> Self {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-cleaner-applications-contract-\(UUID().uuidString)", isDirectory: true)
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
            try makeApplication(
                index: index,
                root: applicationsRoot
            )
        }

        var expectedPaths: Set<String> = []
        var unknownPaths: Set<String> = []
        for index in 0..<37 {
            let url = residualRoots[.containers]!
                .appendingPathComponent(bundleIdentifier(index), isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data(repeating: UInt8(index), count: 64 + index).write(
                to: url.appendingPathComponent("payload.bin")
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
            try data.write(to: url)
            expectedPaths.insert(url.path)
            if index >= 200 { unknownPaths.insert(url.path) }
        }

        let nonLaunchRoots = ApplicationAssociationRoot.allCases.filter {
            $0 != .launchAgents && $0 != .launchDaemons
        }
        var random = ApplicationPerformanceLCG(seed: seed)
        for index in 287..<5_000 {
            let associationRoot = nonLaunchRoots[random.int(nonLaunchRoots.count)]
            let name = String(
                format: "unknown%016llx%04d",
                random.next(),
                index
            )
            let url = residualRoots[associationRoot]!.appendingPathComponent(name)
            try Data([UInt8(truncatingIfNeeded: random.next())]).write(to: url)
            expectedPaths.insert(url.path)
            unknownPaths.insert(url.path)
        }

        return Self(
            root: root,
            applicationsRoot: applicationsRoot,
            residualRoots: residualRoots,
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

private struct ApplicationPerformanceLCG {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state >> 11
    }

    mutating func int(_ upperBound: Int) -> Int {
        Int(next() % UInt64(upperBound))
    }
}
