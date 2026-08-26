import Foundation
import Testing
@testable import MacCleanerCore

@Suite("Residual discovery snapshot builder")
struct ResidualDiscoverySnapshotBuilderTests {
    @Test("200 apps and 5000 candidates are associated in one shallow pass")
    func boundedDiscoveryDoesNotMultiplyIOByApplicationCount() async throws {
        let roots = fixtureRoots(prefix: "/residual-fixture")
        let applications = (0..<200).map { index in
            fixtureApp(
                name: "Product\(index)",
                bundleID: "com.vendor\(index).product\(index)",
                path: "/Applications/Product\(index).app"
            )
        }
        let catalog = InstalledApplicationCatalog(applications: applications)

        var entries: [String: [ResidualDirectoryEntry]] = [:]
        let rootValues = ApplicationAssociationRoot.allCases
        #expect(rootValues.count == 14)
        for index in 0..<5_000 {
            let root = rootValues[index % rootValues.count]
            let rootPath = roots[root]!.path
            entries[rootPath, default: []].append(ResidualDirectoryEntry(
                path: "\(rootPath)/unrelated-\(index)",
                name: "unrelated-\(index)",
                isDirectory: true
            ))
        }

        // Only the three explicitly permitted roots get one known vendor directory.
        for root in [
            ApplicationAssociationRoot.applicationSupport,
            .caches,
            .logs,
        ] {
            let rootPath = roots[root]!.path
            let vendorPath = "\(rootPath)/vendor0"
            entries[rootPath, default: []].append(ResidualDirectoryEntry(
                path: vendorPath,
                name: "vendor0",
                isDirectory: true
            ))
            entries[vendorPath] = [ResidualDirectoryEntry(
                path: "\(vendorPath)/product0",
                name: "product0",
                isDirectory: true
            )]
        }

        let launchAgentRoot = roots[.launchAgents]!.path
        let launchDaemonRoot = roots[.launchDaemons]!.path
        let agentPath = "\(launchAgentRoot)/agent.plist"
        let daemonPath = "\(launchDaemonRoot)/daemon.plist"
        entries[launchAgentRoot, default: []].append(ResidualDirectoryEntry(
            path: agentPath,
            name: "agent.plist",
            isDirectory: false
        ))
        entries[launchDaemonRoot, default: []].append(ResidualDirectoryEntry(
            path: daemonPath,
            name: "daemon.plist",
            isDirectory: false
        ))

        let fileSystem = CountingResidualFileSystem(
            entries: entries,
            data: [
                agentPath: launchPlist(label: "com.vendor0.product0.helper"),
                daemonPath: launchPlist(program: "/Applications/Product0.app/Contents/MacOS/helper"),
            ]
        )
        let measurements = CountingResidualMeasurementProvider()
        let builder = ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            fileSystem: fileSystem,
            ruleStore: emptyRuleStore(roots: roots),
            measurementProvider: measurements,
            now: { Date(timeIntervalSince1970: 100) }
        )

        let snapshot = try await builder.build(catalog: catalog)

        for root in ApplicationAssociationRoot.allCases {
            #expect(fileSystem.enumerationCount(at: roots[root]!.path) == 1)
        }
        let expectedVendorPaths = Set([
            "\(roots[.applicationSupport]!.path)/vendor0",
            "\(roots[.caches]!.path)/vendor0",
            "\(roots[.logs]!.path)/vendor0",
        ])
        #expect(fileSystem.enumeratedPaths.subtracting(Set(roots.values.map(\.path))) == expectedVendorPaths)
        #expect(expectedVendorPaths.allSatisfy { fileSystem.enumerationCount(at: $0) == 1 })
        #expect(fileSystem.dataReadCount(at: agentPath) == 1)
        #expect(fileSystem.dataReadCount(at: daemonPath) == 1)
        #expect(snapshot.enumerationMetrics.launchPlistParseCount == 2)
        #expect(snapshot.enumerationMetrics.candidateAssociationCount == snapshot.candidateFacts.count)
        #expect(snapshot.enumerationMetrics.candidateAssociationCount < applications.count * 5_000)

        let ioBeforeQueries = fileSystem.totalIOCount
        let measurementCallsBeforeQueries = await measurements.callCount
        for app in applications {
            _ = snapshot.residuals(for: app.catalogKey)
        }
        #expect(fileSystem.totalIOCount == ioBeforeQueries)
        #expect(await measurements.callCount == measurementCallsBeforeQueries)
    }

    @Test("ownership is conservative and rule plus generic hits deduplicate by canonical path")
    func ownershipEvidenceAndDeduplication() async throws {
        let roots = fixtureRoots(prefix: "/ownership-fixture")
        let foo = fixtureApp(
            name: "Foo",
            bundleID: "com.acme.foo",
            path: "/Applications/Foo.app",
            executableName: "FooExec"
        )
        let sharedSystem = fixtureApp(
            name: "Shared System",
            bundleID: "com.shared.product",
            path: "/Applications/Shared.app"
        )
        let sharedUser = fixtureApp(
            name: "Shared User",
            bundleID: "com.shared.product",
            path: "/Users/test/Applications/Shared.app"
        )
        let catalog = InstalledApplicationCatalog(applications: [foo, sharedSystem, sharedUser])

        let preferencePath = roots[.preferences]!.appendingPathComponent("com.acme.foo.plist").path
        let cachePath = roots[.caches]!.appendingPathComponent("com.acme.foo").path
        let supportPath = roots[.applicationSupport]!.appendingPathComponent("Foo").path
        let sharedContainerPath = roots[.containers]!.appendingPathComponent("com.shared.product").path
        let groupPath = roots[.groupContainers]!.appendingPathComponent("group.com.acme.foo").path
        let launchPath = roots[.launchAgents]!.appendingPathComponent("opaque.plist").path
        let launchArgumentsPath = roots[.launchAgents]!
            .appendingPathComponent("arguments.plist").path
        let unreadableLaunchPath = roots[.launchDaemons]!
            .appendingPathComponent("com.acme.foo.helper.plist").path
        let diagnosticPath = roots[.userDiagnosticReports]!
            .appendingPathComponent("Foo_2026-08-27.ips").path

        var entries = emptyEntries(roots: roots)
        entries[roots[.preferences]!.path] = [entry(preferencePath, directory: false)]
        entries[roots[.caches]!.path] = [entry(cachePath, directory: true)]
        entries[roots[.applicationSupport]!.path] = [entry(supportPath, directory: true)]
        entries[roots[.containers]!.path] = [entry(sharedContainerPath, directory: true)]
        entries[roots[.groupContainers]!.path] = [entry(groupPath, directory: true)]
        entries[roots[.launchAgents]!.path] = [
            entry(launchPath, directory: false),
            entry(launchArgumentsPath, directory: false),
        ]
        entries[roots[.launchDaemons]!.path] = [entry(unreadableLaunchPath, directory: false)]
        entries[roots[.userDiagnosticReports]!.path] = [entry(diagnosticPath, directory: false)]

        let fileSystem = CountingResidualFileSystem(
            entries: entries,
            data: [
                launchPath: launchPlist(
                    program: "/Applications/Foo.app/Contents/MacOS/FooHelper"
                ),
                launchArgumentsPath: launchPlist(programArguments: [
                    "/bin/sh",
                    "/Applications/Foo.app/Contents/Resources/start.sh",
                ]),
            ]
        )
        let identity = FileIdentity(device: 1, inode: 10, kind: .directory)
        let measurements = CountingResidualMeasurementProvider(defaultMeasurement: .init(
            allocatedBytes: 4_096,
            fileIdentity: identity
        ))
        await measurements.setMeasurement(
            .init(allocatedBytes: 0, fileIdentity: nil),
            at: unreadableLaunchPath
        )
        let rules = ruleStore(
            roots: roots,
            bundleID: foo.bundleID,
            paths: [[
                "root": "caches",
                "template": "${bundleID}",
                "ownership": "exclusive",
            ]]
        )
        let builder = ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            fileSystem: fileSystem,
            ruleStore: rules,
            measurementProvider: measurements
        )

        let snapshot = try await builder.build(catalog: catalog)
        let fooItems = snapshot.residuals(for: foo.catalogKey).groups.flatMap(\.items)
        let byPath = Dictionary(uniqueKeysWithValues: fooItems.map { ($0.path, $0) })

        #expect(byPath[preferencePath]?.ownership == .exclusive)
        #expect(byPath[preferencePath]?.canBulkSelect == true)
        #expect(byPath[cachePath]?.ownership == .exclusive)
        #expect(fooItems.filter { $0.path == cachePath }.count == 1)
        #expect(byPath[cachePath]?.evidence.map(\.code).contains("rule.exact") == true)
        #expect(byPath[cachePath]?.evidence.map(\.code).contains("bundle.boundary") == true)
        #expect(byPath[cachePath]?.evidence == byPath[cachePath]?.evidence.sorted {
            $0.code == $1.code ? $0.detail < $1.detail : $0.code < $1.code
        })
        #expect(Set(byPath[cachePath]?.evidence ?? []).count == byPath[cachePath]?.evidence.count)
        #expect(byPath[supportPath]?.ownership == .heuristic)
        #expect(byPath[supportPath]?.canBulkSelect == false)
        #expect(byPath[groupPath]?.ownership == .shared)
        #expect(byPath[launchPath]?.ownership == .exclusive)
        #expect(byPath[launchArgumentsPath]?.ownership == .exclusive)
        #expect(byPath[unreadableLaunchPath]?.ownership == .unknown)
        #expect(byPath[unreadableLaunchPath]?.canBulkSelect == false)
        #expect(byPath[unreadableLaunchPath]?.size == 0)
        #expect(byPath[diagnosticPath]?.ownership == .heuristic)
        #expect(byPath[diagnosticPath]?.canBulkSelect == false)

        let sharedItems = snapshot.residuals(for: sharedSystem.catalogKey).groups.flatMap(\.items)
        let shared = sharedItems.first { $0.path == sharedContainerPath }
        #expect(shared?.ownership == .shared)
        #expect(shared?.associatedApplicationKeys == Set([sharedSystem.catalogKey, sharedUser.catalogKey]))

        let plannedRoots = await measurements.lastPlannedRoots
        #expect(plannedRoots == TraversalRootPlanner.minimalRoots(fooItems.map(\.path) + sharedItems.map(\.path)))
        #expect(snapshot.diagnostics.contains { $0.path == unreadableLaunchPath })
    }

    @Test("root signatures catalog generation refresh and uninstall invalidate the session cache")
    func snapshotStoreInvalidation() async throws {
        let roots = fixtureRoots(prefix: "/cache-fixture")
        let app = fixtureApp(name: "Foo", bundleID: "com.acme.foo", path: "/Applications/Foo.app")
        let catalog = InstalledApplicationCatalog(applications: [app])
        let fileSystem = CountingResidualFileSystem(entries: emptyEntries(roots: roots))
        let buildCounter = ResidualBuildCounter()
        let builder = ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            fileSystem: fileSystem,
            ruleStore: emptyRuleStore(roots: roots),
            measurementProvider: CountingResidualMeasurementProvider(),
            buildDidStart: { buildCounter.increment() }
        )
        let store = ResidualDiscoverySnapshotStore(builder: builder)

        _ = try await store.snapshot(for: catalog)
        _ = try await store.snapshot(for: catalog)
        #expect(buildCounter.value == 1)

        fileSystem.setModificationNanoseconds(2, at: roots[.caches]!.path)
        _ = try await store.snapshot(for: catalog)
        #expect(buildCounter.value == 2)

        _ = try await store.snapshot(for: InstalledApplicationCatalog(applications: [app]))
        #expect(buildCounter.value == 3)

        await store.refresh()
        _ = try await store.snapshot(for: catalog)
        #expect(buildCounter.value == 4)

        await store.uninstallDidComplete()
        _ = try await store.snapshot(for: catalog)
        #expect(buildCounter.value == 5)
    }

    @Test("real temporary fixture keeps per-item physical sizes after root minimization")
    func realFileSystemIntegrationPreservesChildSizes() async throws {
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("residual-snapshot-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let roots = fixtureRoots(prefix: temporary.path)
        for root in roots.values {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        let app = fixtureApp(name: "Widget", bundleID: "com.acme.foo", path: "/Applications/Foo.app")
        let cache = roots[.caches]!.appendingPathComponent("acme", isDirectory: true)
        let child = cache.appendingPathComponent("foo", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 8_192).write(to: child.appendingPathComponent("data.bin"))
        try Data(repeating: 2, count: 8_192).write(to: cache.appendingPathComponent("vendor.bin"))

        let rules = ruleStore(
            roots: roots,
            bundleID: app.bundleID,
            paths: [
                ["root": "caches", "template": "acme", "ownership": "exclusive"],
                ["root": "caches", "template": "acme/foo", "ownership": "exclusive"],
            ]
        )

        let snapshot = try await ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            ruleStore: rules
        ).build(catalog: InstalledApplicationCatalog(applications: [app]))
        let items = snapshot.residuals(for: app.catalogKey).groups.flatMap(\.items)
        let parentItem = items.first { $0.path == cache.path }
        let childItem = items.first { $0.path == child.path }

        #expect(snapshot.enumerationMetrics.plannedTraversalRootCount == 1)
        #expect((parentItem?.size ?? 0) > (childItem?.size ?? 0))
        #expect(childItem?.size ?? 0 > 0)
        #expect(parentItem?.fileIdentity?.kind == .directory)
        #expect(childItem?.fileIdentity?.kind == .directory)
    }
}

private func fixtureRoots(prefix: String) -> [ApplicationAssociationRoot: URL] {
    Dictionary(uniqueKeysWithValues: ApplicationAssociationRoot.allCases.map {
        ($0, URL(fileURLWithPath: "\(prefix)/\($0.rawValue)", isDirectory: true))
    })
}

private func emptyEntries(
    roots: [ApplicationAssociationRoot: URL]
) -> [String: [ResidualDirectoryEntry]] {
    Dictionary(uniqueKeysWithValues: roots.values.map { ($0.path, []) })
}

private func entry(_ path: String, directory: Bool) -> ResidualDirectoryEntry {
    ResidualDirectoryEntry(
        path: path,
        name: (path as NSString).lastPathComponent,
        isDirectory: directory
    )
}

private func fixtureApp(
    name: String,
    bundleID: String,
    path: String,
    executableName: String? = nil
) -> InstalledApp {
    let tokens = InstalledApp.vendorProductTokens(bundleIdentifier: bundleID)
    return InstalledApp(
        catalogKey: ApplicationCatalogKey(bundleIdentifier: bundleID, canonicalPath: path),
        name: name,
        executableName: executableName,
        bundleID: bundleID,
        version: "1",
        path: path,
        bundleSize: 1,
        iconPath: nil,
        vendorToken: tokens.vendor,
        productToken: tokens.product,
        fileIdentity: nil
    )
}

private func emptyRuleStore(
    roots: [ApplicationAssociationRoot: URL]
) -> ApplicationAssociationRuleStore {
    ApplicationAssociationRuleStore(
        data: Data("{\"version\":1,\"applications\":[]}".utf8),
        rootURLs: roots
    )
}

private func ruleStore(
    roots: [ApplicationAssociationRoot: URL],
    bundleID: String,
    paths: [[String: String]]
) -> ApplicationAssociationRuleStore {
    let object: [String: Any] = [
        "version": 1,
        "applications": [[
            "bundleIdentifier": bundleID,
            "aliases": [],
            "paths": paths,
        ]],
    ]
    return ApplicationAssociationRuleStore(
        data: try! JSONSerialization.data(withJSONObject: object),
        rootURLs: roots
    )
}

private func launchPlist(
    label: String? = nil,
    program: String? = nil,
    programArguments: [String]? = nil
) -> Data {
    var object: [String: Any] = [:]
    if let label { object["Label"] = label }
    if let program { object["Program"] = program }
    if let programArguments { object["ProgramArguments"] = programArguments }
    return try! PropertyListSerialization.data(
        fromPropertyList: object,
        format: .binary,
        options: 0
    )
}

private final class CountingResidualFileSystem: ResidualDiscoveryFileSystem, @unchecked Sendable {
    private let lock = NSLock()
    private let entries: [String: [ResidualDirectoryEntry]]
    private let data: [String: Data]
    private var enumerationCounts: [String: Int] = [:]
    private var dataReadCounts: [String: Int] = [:]
    private var modificationNanoseconds: [String: Int64] = [:]

    init(entries: [String: [ResidualDirectoryEntry]], data: [String: Data] = [:]) {
        self.entries = entries
        self.data = data
    }

    func directoryEntries(at path: String) throws -> [ResidualDirectoryEntry] {
        lock.lock()
        enumerationCounts[path, default: 0] += 1
        let value = entries[path] ?? []
        lock.unlock()
        return value
    }

    func data(at path: String) -> Data? {
        lock.lock()
        dataReadCounts[path, default: 0] += 1
        let value = data[path]
        lock.unlock()
        return value
    }

    func rootSignature(at path: String) -> ResidualRootSignature {
        lock.lock()
        let modification = modificationNanoseconds[path] ?? 1
        lock.unlock()
        return ResidualRootSignature(path: path, exists: true, modificationNanoseconds: modification)
    }

    func enumerationCount(at path: String) -> Int {
        lock.lock()
        let value = enumerationCounts[path] ?? 0
        lock.unlock()
        return value
    }

    func dataReadCount(at path: String) -> Int {
        lock.lock()
        let value = dataReadCounts[path] ?? 0
        lock.unlock()
        return value
    }

    var enumeratedPaths: Set<String> {
        lock.lock()
        let value = Set(enumerationCounts.keys)
        lock.unlock()
        return value
    }

    var totalIOCount: Int {
        lock.lock()
        let value = enumerationCounts.values.reduce(0, +) + dataReadCounts.values.reduce(0, +)
        lock.unlock()
        return value
    }

    func setModificationNanoseconds(_ value: Int64, at path: String) {
        lock.lock()
        modificationNanoseconds[path] = value
        lock.unlock()
    }
}

private actor CountingResidualMeasurementProvider: ResidualPathMeasurementProviding {
    private let defaultMeasurement: ResidualPathMeasurement
    private var measurements: [String: ResidualPathMeasurement] = [:]
    private(set) var callCount = 0
    private(set) var lastPlannedRoots: [String] = []

    init(
        defaultMeasurement: ResidualPathMeasurement = ResidualPathMeasurement(
            allocatedBytes: 4_096,
            fileIdentity: FileIdentity(device: 1, inode: 1, kind: .directory)
        )
    ) {
        self.defaultMeasurement = defaultMeasurement
    }

    nonisolated func measurements(
        for facts: [ResidualCandidateFact],
        plannedRoots: [String]
    ) async -> [String: ResidualPathMeasurement] {
        await record(plannedRoots: plannedRoots)
        var result: [String: ResidualPathMeasurement] = [:]
        for fact in facts {
            result[fact.path] = await measurement(at: fact.path)
        }
        return result
    }

    func setMeasurement(_ measurement: ResidualPathMeasurement, at path: String) {
        measurements[path] = measurement
    }

    private func record(plannedRoots: [String]) {
        callCount += 1
        lastPlannedRoots = plannedRoots
    }

    private func measurement(at path: String) -> ResidualPathMeasurement {
        measurements[path] ?? defaultMeasurement
    }
}

private final class ResidualBuildCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        let value = count
        lock.unlock()
        return value
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}
