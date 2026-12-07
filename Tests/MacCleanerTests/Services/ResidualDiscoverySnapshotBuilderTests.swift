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

        let ruleProbeEntries = Dictionary(uniqueKeysWithValues: applications.map { app in
            let path = roots[.caches]!
                .appendingPathComponent("rules/\(app.name)", isDirectory: true).path
            return (path, entry(path, directory: true))
        })
        let fileSystem = CountingResidualFileSystem(
            entries: entries,
            data: [
                agentPath: launchPlist(label: "com.vendor0.product0.helper"),
                daemonPath: launchPlist(program: "/Applications/Product0.app/Contents/MacOS/helper"),
            ],
            probeEntries: ruleProbeEntries
        )
        let measurements = CountingResidualMeasurementProvider()
        let builder = ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            fileSystem: fileSystem,
            ruleStore: ruleStore(roots: roots, applications: applications),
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
        #expect(snapshot.enumerationMetrics.rulePathProbeCount == applications.count)
        #expect(ruleProbeEntries.keys.allSatisfy { fileSystem.probeCount(at: $0) == 1 })

        let ioBeforeQueries = fileSystem.totalIOCount
        let measurementCallsBeforeQueries = await measurements.callCount
        for app in applications {
            _ = snapshot.residuals(for: app.catalogKey)
        }
        #expect(fileSystem.totalIOCount == ioBeforeQueries)
        #expect(await measurements.callCount == measurementCallsBeforeQueries)
    }

    @Test("launch program ownership scales with app path depth instead of installed app count")
    func launchProgramLookupUsesCanonicalPathIndex() async throws {
        let roots = fixtureRoots(prefix: "/launch-path-index")
        let applications = (0..<200).map { index in
            fixtureApp(
                name: "Product\(index)",
                bundleID: "com.vendor\(index).product\(index)",
                path: "/Applications/Product\(index).app"
            )
        }
        let launchRoot = roots[.launchAgents]!.path
        let launchPaths = (0..<1_000).map { "\(launchRoot)/helper-\($0).plist" }
        var entries = emptyEntries(roots: roots)
        entries[launchRoot] = launchPaths.map { entry($0, directory: false) }
        let data = Dictionary(uniqueKeysWithValues: launchPaths.enumerated().map { index, path in
            (
                path,
                launchPlist(program: "\(applications[0].path)/Contents/Helpers/Nested.app/Contents/MacOS/helper-\(index)")
            )
        })
        let fileSystem = CountingResidualFileSystem(entries: entries, data: data)

        let snapshot = try await ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            fileSystem: fileSystem,
            ruleStore: emptyRuleStore(roots: roots),
            measurementProvider: CountingResidualMeasurementProvider()
        ).build(catalog: InstalledApplicationCatalog(applications: applications))

        #expect(snapshot.enumerationMetrics.launchPlistParseCount == launchPaths.count)
        #expect(snapshot.enumerationMetrics.launchAppPathLookupCount == launchPaths.count * 2)
        #expect(snapshot.residuals(for: applications[0]).totalItemCount == launchPaths.count)
        #expect(launchPaths.allSatisfy { fileSystem.dataReadCount(at: $0) == 1 })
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
        #expect(byPath[cachePath]?.evidence.map(\.code).contains("bundle.exact") == true)
        #expect(byPath[cachePath]?.evidence == byPath[cachePath]?.evidence.sorted {
            $0.code == $1.code ? $0.detail < $1.detail : $0.code < $1.code
        })
        #expect(Set(byPath[cachePath]?.evidence ?? []).count == byPath[cachePath]?.evidence.count)
        #expect(byPath[supportPath]?.ownership == .heuristic)
        #expect(byPath[supportPath]?.canBulkSelect == false)
        #expect(byPath[groupPath]?.ownership == .shared)
        #expect(byPath[launchPath]?.ownership == .exclusive)
        #expect(byPath[launchArgumentsPath] == nil)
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
        #expect(plannedRoots == TraversalRootPlanner.minimalRoots([
            cachePath,
            supportPath,
            sharedContainerPath,
            groupPath,
        ]))
        #expect(snapshot.diagnostics.contains { $0.path == unreadableLaunchPath })
    }

    @Test("generic shallow symlinks keep no-follow operational paths and identities")
    func genericShallowSymlinksNeverBecomeTheirTargets() async throws {
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("residual-operational-symlinks-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let roots = fixtureRoots(prefix: temporary.appendingPathComponent("roots").path)
        for root in roots.values {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        let app = fixtureApp(
            name: "Foo",
            bundleID: "com.acme.foo",
            path: "/Applications/Foo.app"
        )

        let otherRootFile = roots[.caches]!.appendingPathComponent("foreign-target.bin")
        try Data(repeating: 0xA, count: 128 * 1_024).write(to: otherRootFile)
        let rootDirectoryTarget = roots[.logs]!
        try Data(repeating: 0xB, count: 128 * 1_024).write(
            to: rootDirectoryTarget.appendingPathComponent("large-log.bin")
        )
        let outsideDirectory = temporary.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDirectory, withIntermediateDirectories: true)
        try Data(repeating: 0xC, count: 128 * 1_024).write(
            to: outsideDirectory.appendingPathComponent("large-outside.bin")
        )

        let links = [
            roots[.preferences]!.appendingPathComponent("com.acme.foo.plist"),
            roots[.containers]!.appendingPathComponent("com.acme.foo"),
            roots[.httpStorages]!.appendingPathComponent("com.acme.foo"),
        ]
        try FileManager.default.createSymbolicLink(at: links[0], withDestinationURL: otherRootFile)
        try FileManager.default.createSymbolicLink(at: links[1], withDestinationURL: rootDirectoryTarget)
        try FileManager.default.createSymbolicLink(at: links[2], withDestinationURL: outsideDirectory)

        let snapshot = try await ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            ruleStore: emptyRuleStore(roots: roots)
        ).build(catalog: InstalledApplicationCatalog(applications: [app]))
        let factsByPath = Dictionary(uniqueKeysWithValues: snapshot.candidateFacts.map {
            ($0.path, $0)
        })
        let itemsByPath = Dictionary(uniqueKeysWithValues: snapshot
            .residuals(for: app)
            .groups
            .flatMap(\.items)
            .map { ($0.path, $0) })

        #expect(snapshot.enumerationMetrics.plannedTraversalRootCount == 0)
        #expect(Set(itemsByPath.keys) == Set(links.map(\.path)))
        for link in links {
            let metadata = try POSIXFileMetadataProvider().metadataSync(at: link.path)
            let fact = try #require(factsByPath[link.path])
            let item = try #require(itemsByPath[link.path])
            #expect(!fact.isDirectory)
            #expect(metadata.identity.kind == .symbolicLink)
            #expect(item.path == link.path)
            #expect(item.fileIdentity == metadata.identity)
            #expect(item.size == metadata.allocatedSize)
            #expect(item.canBulkSelect)
        }
        #expect(itemsByPath[otherRootFile.path] == nil)
        #expect(itemsByPath[rootDirectoryTarget.path] == nil)
        #expect(itemsByPath[outsideDirectory.path] == nil)
    }

    @Test("shallow entries must stay lexically contained by their declared source root")
    func genericShallowEntriesRejectLexicalRootEscape() async throws {
        let roots = fixtureRoots(prefix: "/lexical-root-containment")
        let app = fixtureApp(
            name: "Foo",
            bundleID: "com.acme.foo",
            path: "/Applications/Foo.app"
        )
        let escaped = "/outside/com.acme.foo.plist"
        var entries = emptyEntries(roots: roots)
        entries[roots[.preferences]!.path] = [entry(escaped, directory: false)]

        let snapshot = try await ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            fileSystem: CountingResidualFileSystem(entries: entries),
            ruleStore: emptyRuleStore(roots: roots),
            measurementProvider: CountingResidualMeasurementProvider()
        ).build(catalog: InstalledApplicationCatalog(applications: [app]))

        #expect(!snapshot.candidateFacts.contains { $0.path == escaped })
        #expect(snapshot.residuals(for: app).isEmpty)
    }

    @Test("generic operational paths are never retargeted by canonical lookup races")
    func genericOperationalPathIsolatedFromCanonicalLookup() async throws {
        let roots = fixtureRoots(prefix: "/generic-canonical-isolation")
        let app = fixtureApp(
            name: "Foo",
            bundleID: "com.acme.foo",
            path: "/Applications/Foo.app"
        )
        let operationalPath = roots[.preferences]!
            .appendingPathComponent("com.acme.foo.plist").path
        var entries = emptyEntries(roots: roots)
        entries[roots[.preferences]!.path] = [entry(operationalPath, directory: false)]
        let canonicalizer = ResidualCanonicalizationProbe(
            watchedPath: operationalPath,
            alternatingTargets: ["/outside/first", "/outside/second"]
        )

        let snapshot = try await ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            fileSystem: CountingResidualFileSystem(entries: entries),
            ruleStore: emptyRuleStore(roots: roots),
            measurementProvider: CountingResidualMeasurementProvider(),
            canonicalize: { canonicalizer.canonicalize($0) }
        ).build(catalog: InstalledApplicationCatalog(applications: [app]))

        let item = try #require(snapshot.residuals(for: app).groups.flatMap(\.items).first)
        #expect(item.path == operationalPath)
        #expect(canonicalizer.watchedPathCallCount == 0)
    }

    @Test("mixed ownership evidence always keeps the most conservative risk")
    func mixedOwnershipCannotBecomeBulkSelectable() async throws {
        let roots = fixtureRoots(prefix: "/mixed-ownership")
        let app = fixtureApp(
            name: "Foo",
            bundleID: "com.acme.foo",
            path: "/Applications/Foo.app"
        )
        let heuristicAndExclusive = roots[.caches]!.appendingPathComponent("Foo").path
        let unknownAndExclusive = roots[.launchDaemons]!
            .appendingPathComponent("com.acme.foo.plist").path
        let sharedAndExclusive = roots[.groupContainers]!
            .appendingPathComponent("group.com.acme.foo").path
        var entries = emptyEntries(roots: roots)
        entries[roots[.caches]!.path] = [entry(heuristicAndExclusive, directory: true)]
        entries[roots[.launchDaemons]!.path] = [entry(unknownAndExclusive, directory: false)]
        entries[roots[.groupContainers]!.path] = [entry(sharedAndExclusive, directory: true)]
        let rules = ruleStore(
            roots: roots,
            bundleID: app.bundleID,
            paths: [
                ["root": "caches", "template": "Foo", "ownership": "exclusive"],
                ["root": "launchDaemons", "template": "com.acme.foo.plist", "ownership": "exclusive"],
                ["root": "groupContainers", "template": "group.com.acme.foo", "ownership": "exclusive"],
            ]
        )

        let items = try await ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            fileSystem: CountingResidualFileSystem(entries: entries),
            ruleStore: rules,
            measurementProvider: CountingResidualMeasurementProvider()
        ).build(catalog: InstalledApplicationCatalog(applications: [app]))
            .residuals(for: app)
            .groups
            .flatMap(\.items)
        let byPath = Dictionary(uniqueKeysWithValues: items.map { ($0.path, $0) })

        #expect(byPath[heuristicAndExclusive]?.ownership == .heuristic)
        #expect(byPath[unknownAndExclusive]?.ownership == .unknown)
        #expect(byPath[sharedAndExclusive]?.ownership == .shared)
        #expect(byPath.values.allSatisfy { !$0.canBulkSelect })
    }

    @Test("incomplete or missing measurements never keep size identity or bulk eligibility")
    func incompleteMeasurementsRemainVisibleButUnselectable() async throws {
        let roots = fixtureRoots(prefix: "/measurement-fixture")
        let app = fixtureApp(
            name: "Foo",
            bundleID: "com.acme.foo",
            path: "/Applications/Foo.app"
        )
        let incompletePath = roots[.caches]!.appendingPathComponent(app.bundleID).path
        let missingPath = roots[.preferences]!
            .appendingPathComponent("\(app.bundleID).plist").path
        var entries = emptyEntries(roots: roots)
        entries[roots[.caches]!.path] = [entry(incompletePath, directory: true)]
        entries[roots[.preferences]!.path] = [entry(missingPath, directory: false)]
        let measurements = CountingResidualMeasurementProvider(defaultMeasurement: nil)
        await measurements.setMeasurement(
            ResidualPathMeasurement(
                allocatedBytes: 99_999,
                fileIdentity: FileIdentity(device: 7, inode: 9, kind: .directory),
                completed: false
            ),
            at: incompletePath
        )
        let builder = ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            fileSystem: CountingResidualFileSystem(entries: entries),
            ruleStore: emptyRuleStore(roots: roots),
            measurementProvider: measurements
        )

        let snapshot = try await builder.build(
            catalog: InstalledApplicationCatalog(applications: [app])
        )
        let byPath = Dictionary(uniqueKeysWithValues: snapshot
            .residuals(for: app)
            .groups
            .flatMap(\.items)
            .map { ($0.path, $0) })

        for path in [incompletePath, missingPath] {
            let item = try #require(byPath[path])
            #expect(item.size == 0)
            #expect(item.fileIdentity == nil)
            #expect(!item.canBulkSelect)
            #expect(item.evidence.contains {
                $0.code == "measurement.unavailable" && $0.detail == "物理计量未完整完成"
            })
            #expect(snapshot.diagnostics.contains {
                $0.path == path
                    && $0.reason == .measurementUnavailable
                    && $0.detail == "物理计量未完整完成"
            })
        }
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

    @Test("root replacement invalidates cache even when modification time is unchanged")
    func rootIdentityReplacementInvalidatesSnapshot() async throws {
        let roots = fixtureRoots(prefix: "/root-identity")
        let app = fixtureApp(
            name: "Foo",
            bundleID: "com.acme.foo",
            path: "/Applications/Foo.app"
        )
        let fileSystem = CountingResidualFileSystem(entries: emptyEntries(roots: roots))
        let cacheRoot = roots[.caches]!.path
        fileSystem.setIdentity(device: 1, inode: 10, at: cacheRoot)
        let buildCounter = ResidualBuildCounter()
        let store = ResidualDiscoverySnapshotStore(builder: ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            fileSystem: fileSystem,
            ruleStore: emptyRuleStore(roots: roots),
            measurementProvider: CountingResidualMeasurementProvider(),
            buildDidStart: { buildCounter.increment() }
        ))
        let catalog = InstalledApplicationCatalog(applications: [app])

        _ = try await store.snapshot(for: catalog)
        fileSystem.setIdentity(device: 1, inode: 11, at: cacheRoot)
        _ = try await store.snapshot(for: catalog)

        #expect(buildCounter.value == 2)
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
        #expect(snapshot.residuals(for: app).totalSize == parentItem?.size)
        #expect(snapshot.residuals(for: app).reclaimableSize == parentItem?.size)
    }

    @Test("sibling candidates sharing a hard link have stable item sizes and one collection allocation")
    func hardLinkedSiblingsUseCollectionLevelPhysicalAccounting() async throws {
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("residual-hardlinks-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let roots = fixtureRoots(prefix: temporary.path)
        for root in roots.values {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        let app = fixtureApp(
            name: "Widget",
            bundleID: "com.acme.widget",
            path: "/Applications/Widget.app"
        )
        let first = roots[.caches]!.appendingPathComponent("first", isDirectory: true)
        let second = roots[.caches]!.appendingPathComponent("second", isDirectory: true)
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let original = first.appendingPathComponent("shared.bin")
        let linked = second.appendingPathComponent("shared.bin")
        try Data(repeating: 3, count: 16_384).write(to: original)
        try FileManager.default.linkItem(at: original, to: linked)
        let expectedBytes = try #require(
            try? POSIXFileMetadataProvider().metadataSync(at: original.path)
        ).allocatedSize
        let rules = ruleStore(
            roots: roots,
            bundleID: app.bundleID,
            paths: [
                ["root": "caches", "template": "first", "ownership": "exclusive"],
                ["root": "caches", "template": "second", "ownership": "exclusive"],
            ]
        )

        let residuals = try await ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            ruleStore: rules
        ).build(catalog: InstalledApplicationCatalog(applications: [app]))
            .residuals(for: app)
        let items = residuals.groups.flatMap(\.items)
        let sizes = Dictionary(uniqueKeysWithValues: items.map { ($0.path, $0.size) })

        #expect(sizes[first.path] == expectedBytes)
        #expect(sizes[second.path] == expectedBytes)
        #expect(residuals.totalSize == expectedBytes)
        #expect(residuals.reclaimableSize == expectedBytes)

        let oneLinkRule = ruleStore(
            roots: roots,
            bundleID: app.bundleID,
            paths: [[
                "root": "caches",
                "template": "first",
                "ownership": "exclusive",
            ]]
        )
        let oneLinkResiduals = try await ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            ruleStore: oneLinkRule
        ).build(catalog: InstalledApplicationCatalog(applications: [app]))
            .residuals(for: app)
        #expect(oneLinkResiduals.totalSize == expectedBytes)
        #expect(oneLinkResiduals.reclaimableSize == 0)
    }

    @Test("100000 physical objects aggregate once and totals stay constant time after publication")
    func publishedTotalsDoNotReaggregatePhysicalObjects() async throws {
        let roots = fixtureRoots(prefix: "/constant-time-totals")
        let app = fixtureApp(
            name: "Widget",
            bundleID: "com.acme.widget",
            path: "/Applications/Widget.app"
        )
        let cache = roots[.caches]!.appendingPathComponent(app.bundleID).path
        var entries = emptyEntries(roots: roots)
        entries[roots[.caches]!.path] = [entry(cache, directory: true)]
        let objectCount = 100_000
        let bytesPerObject: Int64 = 4_096
        let provider = SyntheticPhysicalMeasurementProvider(
            candidatePath: cache,
            objectCount: objectCount,
            bytesPerObject: bytesPerObject
        )

        let snapshot = try await ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            fileSystem: CountingResidualFileSystem(entries: entries),
            ruleStore: emptyRuleStore(roots: roots),
            measurementProvider: provider
        ).build(catalog: InstalledApplicationCatalog(applications: [app]))
        let residuals = snapshot.residuals(for: app)
        let expected = Int64(objectCount) * bytesPerObject
        let aggregationCount = snapshot.enumerationMetrics.physicalObjectAggregationCount

        #expect(aggregationCount == objectCount)
        #expect(residuals.totalSize == expected)
        #expect(residuals.reclaimableSize == expected)
        #expect(residuals.groups.reduce(Int64(0)) { $0 + $1.totalSize } == expected)
        for _ in 0..<1_000 {
            #expect(residuals.totalSize == expected)
            #expect(residuals.reclaimableSize == expected)
            #expect(residuals.groups[0].totalSize == expected)
        }
        #expect(snapshot.enumerationMetrics.physicalObjectAggregationCount == aggregationCount)
    }

    @Test("5000 non-object siblings publish with one linear item aggregation")
    func nonPhysicalSiblingPublicationSkipsLegacySummaryBootstrap() async throws {
        let roots = fixtureRoots(prefix: "/linear-residual-publication")
        let app = fixtureApp(
            name: "Foo",
            bundleID: "com.acme.foo",
            path: "/Applications/Foo.app"
        )
        let preferenceRoot = roots[.preferences]!.path
        let itemCount = 5_000
        var entries = emptyEntries(roots: roots)
        entries[preferenceRoot] = (0..<itemCount).map { index in
            entry("\(preferenceRoot)/com.acme.foo.item-\(index).plist", directory: false)
        }

        let snapshot = try await ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            fileSystem: CountingResidualFileSystem(entries: entries),
            ruleStore: emptyRuleStore(roots: roots),
            measurementProvider: NonPhysicalSiblingMeasurementProvider(bytesPerItem: 4_096)
        ).build(catalog: InstalledApplicationCatalog(applications: [app]))
        let residuals = snapshot.residuals(for: app)

        #expect(residuals.totalItemCount == itemCount)
        #expect(residuals.totalSize == Int64(itemCount) * 4_096)
        #expect(snapshot.enumerationMetrics.bootstrapSummaryItemScanCount == 0)
        #expect(snapshot.enumerationMetrics.publicationItemAggregationCount == itemCount)
    }

    @Test("cross-group hard links are assigned once so group subtotals equal app totals")
    func crossGroupHardLinksUseOneDeterministicSubtotal() async throws {
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("residual-cross-group-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let roots = fixtureRoots(prefix: temporary.path)
        for root in roots.values {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        let app = fixtureApp(
            name: "Widget",
            bundleID: "com.acme.widget",
            path: "/Applications/Widget.app"
        )
        let cache = roots[.caches]!.appendingPathComponent("cache-data", isDirectory: true)
        let logs = roots[.logs]!.appendingPathComponent("log-data", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let original = cache.appendingPathComponent("shared.bin")
        let linked = logs.appendingPathComponent("shared.bin")
        try Data(repeating: 4, count: 16_384).write(to: original)
        try FileManager.default.linkItem(at: original, to: linked)
        let expectedBytes = try #require(
            try? POSIXFileMetadataProvider().metadataSync(at: original.path)
        ).allocatedSize
        let rules = ruleStore(
            roots: roots,
            bundleID: app.bundleID,
            paths: [
                ["root": "caches", "template": "cache-data", "ownership": "exclusive"],
                ["root": "logs", "template": "log-data", "ownership": "exclusive"],
            ]
        )

        let residuals = try await ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            ruleStore: rules
        ).build(catalog: InstalledApplicationCatalog(applications: [app]))
            .residuals(for: app)

        #expect(residuals.groups.flatMap(\.items).map(\.size) == [expectedBytes, expectedBytes])
        #expect(residuals.totalSize == expectedBytes)
        #expect(residuals.reclaimableSize == expectedBytes)
        #expect(residuals.groups.reduce(Int64(0)) { $0 + $1.totalSize } == residuals.totalSize)
        #expect(residuals.groups.reduce(Int64(0)) { $0 + $1.reclaimableSize }
            == residuals.reclaimableSize)
    }

    @Test("launch ownership uses Program or the first argument and canonical installed app containment")
    func launchProgramSemanticsAreConservative() async throws {
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("residual-launch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let appURL = temporary.appendingPathComponent("Outer.app", isDirectory: true)
        let nestedHelper = appURL
            .appendingPathComponent("Contents/Helpers/Nested.app/Contents/MacOS/helper")
        let external = temporary.appendingPathComponent("external-helper")
        try FileManager.default.createDirectory(
            at: nestedHelper.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data([1]).write(to: nestedHelper)
        try Data([2]).write(to: external)
        let linkedProgram = appURL.appendingPathComponent("Contents/MacOS/linked-helper")
        try FileManager.default.createDirectory(
            at: linkedProgram.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(at: linkedProgram, withDestinationURL: external)
        let app = fixtureApp(
            name: "Outer",
            bundleID: "com.acme.outer",
            path: appURL.resolvingSymlinksInPath().path
        )
        let roots = fixtureRoots(prefix: temporary.appendingPathComponent("roots").path)
        let launchRoot = roots[.launchAgents]!.path
        let programWins = "\(launchRoot)/program-wins.plist"
        let emptyProgramWins = "\(launchRoot)/empty-program-wins.plist"
        let firstArgumentOnly = "\(launchRoot)/first-argument.plist"
        let nested = "\(launchRoot)/nested.plist"
        let escapedSymlink = "\(launchRoot)/escaped.plist"
        var entries = emptyEntries(roots: roots)
        entries[launchRoot] = [
            programWins,
            emptyProgramWins,
            firstArgumentOnly,
            nested,
            escapedSymlink,
        ].map {
            entry($0, directory: false)
        }
        let fileSystem = CountingResidualFileSystem(entries: entries, data: [
            programWins: launchPlist(
                program: "/bin/sh",
                programArguments: [nestedHelper.path]
            ),
            emptyProgramWins: launchPlist(
                program: "   ",
                programArguments: [nestedHelper.path]
            ),
            firstArgumentOnly: launchPlist(programArguments: ["/bin/sh", "-c", nestedHelper.path]),
            nested: launchPlist(program: nestedHelper.path),
            escapedSymlink: launchPlist(program: linkedProgram.path),
        ])
        let builder = ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            fileSystem: fileSystem,
            ruleStore: emptyRuleStore(roots: roots),
            measurementProvider: CountingResidualMeasurementProvider()
        )

        let residualPaths = Set(try await builder.build(
            catalog: InstalledApplicationCatalog(applications: [app])
        ).residuals(for: app).groups.flatMap(\.items).map(\.path))

        #expect(residualPaths.contains(nested))
        #expect(!residualPaths.contains(programWins))
        #expect(!residualPaths.contains(emptyProgramWins))
        #expect(!residualPaths.contains(firstArgumentOnly))
        #expect(!residualPaths.contains(escapedSymlink))
    }

    @Test("launch metadata type errors invalidate every strong ownership field")
    func launchMetadataRequiresStrictFieldTypes() async throws {
        let roots = fixtureRoots(prefix: "/launch-strict-fields")
        let app = fixtureApp(
            name: "Foo",
            bundleID: "com.acme.foo",
            path: "/Applications/Foo.app"
        )
        let launchRoot = roots[.launchAgents]!.path
        let invalidProgram = "\(launchRoot)/com.acme.foo.program.plist"
        let mixedArguments = "\(launchRoot)/com.acme.foo.arguments.plist"
        let emptyArguments = "\(launchRoot)/com.acme.foo.empty.plist"
        let invalidLabel = "\(launchRoot)/com.acme.foo.label.plist"
        let paths = [invalidProgram, mixedArguments, emptyArguments, invalidLabel]
        var entries = emptyEntries(roots: roots)
        entries[launchRoot] = paths.map { entry($0, directory: false) }
        let fileSystem = CountingResidualFileSystem(entries: entries, data: [
            invalidProgram: rawLaunchPlist([
                "Program": 1,
                "ProgramArguments": ["/Applications/Foo.app/Contents/MacOS/Foo"],
            ]),
            mixedArguments: rawLaunchPlist([
                "ProgramArguments": ["/Applications/Foo.app/Contents/MacOS/Foo", 1],
            ]),
            emptyArguments: rawLaunchPlist([
                "ProgramArguments": [],
            ]),
            invalidLabel: rawLaunchPlist([
                "Label": 1,
                "Program": "/Applications/Foo.app/Contents/MacOS/Foo",
            ]),
        ])

        let snapshot = try await ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            fileSystem: fileSystem,
            ruleStore: emptyRuleStore(roots: roots),
            measurementProvider: CountingResidualMeasurementProvider()
        ).build(catalog: InstalledApplicationCatalog(applications: [app]))
        let facts = Dictionary(uniqueKeysWithValues: snapshot.candidateFacts.map {
            ($0.path, $0)
        })
        let items = Dictionary(uniqueKeysWithValues: snapshot
            .residuals(for: app)
            .groups
            .flatMap(\.items)
            .map { ($0.path, $0) })
        let diagnostics = Dictionary(uniqueKeysWithValues: snapshot.diagnostics.map {
            ($0.path, $0)
        })

        #expect(snapshot.enumerationMetrics.launchPlistParseCount == paths.count)
        for path in paths {
            #expect(fileSystem.dataReadCount(at: path) == 1)
            #expect(facts[path]?.launchPlistState == .invalid)
            #expect(facts[path]?.launchMetadata == nil)
            let item = try #require(items[path])
            #expect(item.ownership == .unknown)
            #expect(!item.canBulkSelect)
            #expect(item.evidence.contains { $0.code == "launch.invalid-filename" })
            #expect(!item.evidence.contains {
                $0.code == "launch.program" || $0.code == "launch.label"
            })
            #expect(diagnostics[path]?.reason == .invalidLaunchPlist)
        }
        #expect(diagnostics[invalidProgram]?.detail == "Program 必须为 String")
        #expect(diagnostics[mixedArguments]?.detail == "ProgramArguments 必须为非空 String 数组")
        #expect(diagnostics[emptyArguments]?.detail == "ProgramArguments 必须为非空 String 数组")
        #expect(diagnostics[invalidLabel]?.detail == "Label 必须为 String")
    }

    @Test("only a complete normalized bundle identifier is strong ownership")
    func bundleOwnershipRequiresCompleteExactIdentifier() async throws {
        let roots = fixtureRoots(prefix: "/bundle-strength")
        let base = fixtureApp(
            name: "A",
            bundleID: "com.acme",
            path: "/Applications/Base.app"
        )
        let otherSystem = fixtureApp(
            name: "Café",
            bundleID: "com.acme.other",
            path: "/Applications/Other.app"
        )
        let otherUser = fixtureApp(
            name: "Cafe User",
            bundleID: "com.acme.other",
            path: "/Users/test/Applications/Other.app"
        )
        let exactBase = roots[.preferences]!.appendingPathComponent("COM.ACME.plist").path
        let suffixOther = roots[.preferences]!
            .appendingPathComponent("com.acme.other.helper.plist").path
        let exactOther = roots[.containers]!.appendingPathComponent("COM.ACME.OTHER").path
        let unicodeName = roots[.logs]!.appendingPathComponent("Cafe\u{301}.log").path
        let shortName = roots[.logs]!.appendingPathComponent("A.log").path
        var entries = emptyEntries(roots: roots)
        entries[roots[.preferences]!.path] = [exactBase, suffixOther].map {
            entry($0, directory: false)
        }
        entries[roots[.containers]!.path] = [entry(exactOther, directory: true)]
        entries[roots[.logs]!.path] = [unicodeName, shortName].map {
            entry($0, directory: false)
        }
        let snapshot = try await ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            fileSystem: CountingResidualFileSystem(entries: entries),
            ruleStore: emptyRuleStore(roots: roots),
            measurementProvider: CountingResidualMeasurementProvider()
        ).build(catalog: InstalledApplicationCatalog(
            applications: [base, otherSystem, otherUser]
        ))
        let baseItems = Dictionary(uniqueKeysWithValues: snapshot
            .residuals(for: base)
            .groups.flatMap(\.items).map { ($0.path, $0) })
        let otherItems = Dictionary(uniqueKeysWithValues: snapshot
            .residuals(for: otherSystem)
            .groups.flatMap(\.items).map { ($0.path, $0) })

        #expect(baseItems[exactBase]?.ownership == .exclusive)
        #expect(baseItems[suffixOther] == nil)
        #expect(baseItems[shortName] == nil)
        #expect(otherItems[suffixOther]?.ownership == .shared)
        #expect(otherItems[suffixOther]?.evidence.contains { $0.code == "bundle.boundary" } == true)
        #expect(otherItems[exactOther]?.ownership == .shared)
        #expect(otherItems[unicodeName]?.ownership == .heuristic)
    }

    @Test("name heuristics require an exact normalized token and accept two Han characters")
    func nameHeuristicsUseInformationBearingExactTokens() async throws {
        let roots = fixtureRoots(prefix: "/name-heuristics")
        let foo = fixtureApp(
            name: "Foo",
            bundleID: "com.acme.foo",
            path: "/Applications/Foo.app"
        )
        let chinese = fixtureApp(
            name: "微信",
            bundleID: "com.tencent.xinWeChat",
            path: "/Applications/WeChat.app"
        )
        let deceptive = roots[.logs]!.appendingPathComponent("Foo.app.evil").path
        let exactChinese = roots[.logs]!.appendingPathComponent("微信").path
        var entries = emptyEntries(roots: roots)
        entries[roots[.logs]!.path] = [
            entry(deceptive, directory: true),
            entry(exactChinese, directory: true),
        ]

        let snapshot = try await ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            fileSystem: CountingResidualFileSystem(entries: entries),
            ruleStore: emptyRuleStore(roots: roots),
            measurementProvider: CountingResidualMeasurementProvider()
        ).build(catalog: InstalledApplicationCatalog(applications: [foo, chinese]))

        #expect(!snapshot.residuals(for: foo).groups.flatMap(\.items).contains {
            $0.path == deceptive
        })
        let chineseItem = snapshot.residuals(for: chinese).groups
            .flatMap(\.items)
            .first { $0.path == exactChinese }
        #expect(chineseItem?.ownership == .heuristic)
    }

    @Test("resolved rules probe exact bounded paths even when shallow discovery cannot see them")
    func rulePathsAreIndependentBoundedCandidates() async throws {
        let roots = fixtureRoots(prefix: "/rule-probes")
        let app = fixtureApp(
            name: "Widget",
            bundleID: "com.acme.widget",
            path: "/Applications/Widget.app"
        )
        let nestedDirectory = roots[.caches]!
            .appendingPathComponent("deep/widget", isDirectory: true).path
        let exactFile = roots[.preferences]!
            .appendingPathComponent("deep/com.acme.widget.plist").path
        let missing = roots[.logs]!.appendingPathComponent("deep/missing").path
        let fileSystem = CountingResidualFileSystem(
            entries: emptyEntries(roots: roots),
            probeEntries: [
                nestedDirectory: entry(nestedDirectory, directory: true),
                exactFile: entry(exactFile, directory: false),
            ]
        )
        let rules = ruleStore(
            roots: roots,
            bundleID: app.bundleID,
            paths: [
                ["root": "caches", "template": "deep/widget", "ownership": "exclusive"],
                ["root": "preferences", "template": "deep/com.acme.widget.plist", "ownership": "exclusive"],
                ["root": "logs", "template": "deep/missing", "ownership": "exclusive"],
            ]
        )
        let measurements = CountingResidualMeasurementProvider()

        let snapshot = try await ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            fileSystem: fileSystem,
            ruleStore: rules,
            measurementProvider: measurements
        ).build(catalog: InstalledApplicationCatalog(applications: [app]))
        let paths = Set(snapshot.residuals(for: app).groups.flatMap(\.items).map(\.path))

        #expect(paths == [nestedDirectory, exactFile])
        #expect(fileSystem.probeCount(at: nestedDirectory) == 1)
        #expect(fileSystem.probeCount(at: exactFile) == 1)
        #expect(fileSystem.probeCount(at: missing) == 1)
        #expect(snapshot.enumerationMetrics.rulePathProbeCount == 3)
        #expect(snapshot.enumerationMetrics.plannedTraversalRootCount == 1)
        #expect(await measurements.lastPlannedRoots == [nestedDirectory])
    }

    @Test("one cancelled waiter returns promptly while a shared residual build survives")
    func cancellingOneSnapshotWaiterDoesNotCancelSharedBuild() async throws {
        let roots = fixtureRoots(prefix: "/shared-residual-build")
        let app = fixtureApp(
            name: "Foo",
            bundleID: "com.acme.foo",
            path: "/Applications/Foo.app"
        )
        let cache = roots[.caches]!.appendingPathComponent(app.bundleID).path
        var entries = emptyEntries(roots: roots)
        entries[roots[.caches]!.path] = [entry(cache, directory: true)]
        let measurements = GatedResidualMeasurementProvider()
        let store = ResidualDiscoverySnapshotStore(builder: ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            fileSystem: CountingResidualFileSystem(entries: entries),
            ruleStore: emptyRuleStore(roots: roots),
            measurementProvider: measurements
        ))
        let catalog = InstalledApplicationCatalog(applications: [app])
        let cancelledCompletion = ResidualCompletionFlag()
        let cancelled = Task { try await store.snapshot(for: catalog) }
        Task.detached {
            _ = await cancelled.result
            await cancelledCompletion.markCompleted()
        }
        await measurements.waitUntilFirstCallStarts()
        let survivor = Task { try await store.snapshot(for: catalog) }
        await Task.yield()

        cancelled.cancel()
        #expect(await waitForResidualCompletion(cancelledCompletion))
        #expect(!(await measurements.firstCallObservedCancellation))
        await measurements.releaseFirstCall()
        let snapshot = try await survivor.value

        #expect(snapshot.catalogGeneration == catalog.generation)
        #expect(await measurements.callCount == 1)
    }

    @Test("root changes during a build return the result once without caching it")
    func rootSignatureRaceReturnsUncachedSnapshot() async throws {
        let roots = fixtureRoots(prefix: "/stale-residual-build")
        let app = fixtureApp(
            name: "Foo",
            bundleID: "com.acme.foo",
            path: "/Applications/Foo.app"
        )
        let cache = roots[.caches]!.appendingPathComponent(app.bundleID).path
        var entries = emptyEntries(roots: roots)
        entries[roots[.caches]!.path] = [entry(cache, directory: true)]
        let fileSystem = CountingResidualFileSystem(entries: entries)
        let measurements = GatedResidualMeasurementProvider()
        let counter = ResidualBuildCounter()
        let store = ResidualDiscoverySnapshotStore(builder: ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            fileSystem: fileSystem,
            ruleStore: emptyRuleStore(roots: roots),
            measurementProvider: measurements,
            buildDidStart: { counter.increment() }
        ))
        let catalog = InstalledApplicationCatalog(applications: [app])
        let stale = Task { try await store.snapshot(for: catalog) }
        await measurements.waitUntilFirstCallStarts()

        fileSystem.setModificationNanoseconds(2, at: roots[.caches]!.path)
        await measurements.releaseFirstCall()
        let delivered = try await stale.value
        #expect(delivered.catalogGeneration == catalog.generation)
        #expect(delivered.residuals(for: app.catalogKey) != nil)
        _ = try await store.snapshot(for: catalog)

        #expect(counter.value == 2)
    }

    @Test("versioned product directories under a vendor directory belong to that vendor's app")
    func versionedVendorProductDirectoryIsAssociated() async throws {
        let roots = fixtureRoots(prefix: "/versioned-product")
        let idea = fixtureApp(
            name: "IntelliJ IDEA",
            bundleID: "com.jetbrains.intellij",
            path: "/Applications/IntelliJ IDEA.app"
        )
        let other = fixtureApp(
            name: "Idea Board",
            bundleID: "com.acme.ideaboard",
            path: "/Applications/Idea Board.app"
        )
        let vendor = roots[.applicationSupport]!.appendingPathComponent("JetBrains", isDirectory: true).path
        let versioned = "\(vendor)/IntelliJIdea2026.1"
        let shared = "\(vendor)/consentOptions"
        let foreign = "\(vendor)/IdeaBoard3"
        var entries = emptyEntries(roots: roots)
        entries[roots[.applicationSupport]!.path] = [entry(vendor, directory: true)]
        entries[vendor] = [
            entry(versioned, directory: true),
            entry(shared, directory: true),
            entry(foreign, directory: true),
        ]
        let store = ResidualDiscoverySnapshotStore(builder: ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            fileSystem: CountingResidualFileSystem(entries: entries),
            ruleStore: emptyRuleStore(roots: roots),
            measurementProvider: CountingResidualMeasurementProvider()
        ))
        let snapshot = try await store.snapshot(
            for: InstalledApplicationCatalog(applications: [idea, other])
        )

        let ideaPaths = snapshot.residuals(for: idea.catalogKey).groups.flatMap(\.items).map(\.path)
        let otherPaths = snapshot.residuals(for: other.catalogKey).groups.flatMap(\.items).map(\.path)
        #expect(ideaPaths.contains(versioned))
        #expect(!ideaPaths.contains(shared))
        #expect(!ideaPaths.contains(foreign))
        #expect(!otherPaths.contains(foreign))
    }

    @Test("spacing, version markers, foreign prefixes and helper executables resolve to the right app")
    func looseSpellingsAssociateWithTheNamedApp() async throws {
        let roots = fixtureRoots(prefix: "/loose-spelling")
        let builderX = fixtureApp(name: "HBuilderX", bundleID: "io.dcloud.HBuilderX", path: "/Applications/HBuilderX.app")
        let t3 = fixtureApp(name: "T3 Code (Beta)", bundleID: "com.t3tools.t3code", path: "/Applications/T3 Code.app")
        let navicat = fixtureApp(name: "Navicat Premium", bundleID: "com.navicat.NavicatPremium", path: "/Applications/Navicat Premium.app")
        let studio = fixtureApp(name: "Android Studio", bundleID: "com.google.android.studio", path: "/Applications/Android Studio.app")
        let claude = fixtureApp(name: "Claude", bundleID: "com.anthropic.claudefordesktop", path: "/Applications/Claude.app", executableName: "Claude")
        let handler = fixtureApp(name: "Claude Code URL Handler", bundleID: "com.anthropic.claude-code-url-handler", path: "/Applications/Claude Code URL Handler.app", executableName: "claude")
        let support = roots[.applicationSupport]!.path
        let containers = roots[.containers]!.path
        let google = "\(support)/Google"
        var entries = emptyEntries(roots: roots)
        entries[support] = [
            entry("\(support)/HBuilder X", directory: true),
            entry("\(support)/t3code-v2", directory: true),
            entry("\(support)/Claude", directory: true),
            entry(google, directory: true),
        ]
        entries[google] = [entry("\(google)/AndroidStudio2025.3.3", directory: true)]
        entries[containers] = [entry("\(containers)/com.prect.NavicatPremium.Launcher", directory: true)]
        let store = ResidualDiscoverySnapshotStore(builder: ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            fileSystem: CountingResidualFileSystem(entries: entries),
            ruleStore: emptyRuleStore(roots: roots),
            measurementProvider: CountingResidualMeasurementProvider()
        ))
        let snapshot = try await store.snapshot(for: InstalledApplicationCatalog(
            applications: [builderX, t3, navicat, studio, claude, handler]
        ))
        func paths(_ app: InstalledApp) -> [String] {
            snapshot.residuals(for: app.catalogKey).groups.flatMap(\.items).map(\.path)
        }

        #expect(paths(builderX) == ["\(support)/HBuilder X"])
        #expect(paths(t3) == ["\(support)/t3code-v2"])
        #expect(paths(navicat) == ["\(containers)/com.prect.NavicatPremium.Launcher"])
        #expect(paths(studio) == ["\(google)/AndroidStudio2025.3.3"])
        #expect(paths(claude) == ["\(support)/Claude"])
        #expect(paths(handler).isEmpty)
    }

    @Test("enumerated vendor directory signatures invalidate cached snapshots")
    func vendorDirectoryMutationInvalidatesSnapshot() async throws {
        let roots = fixtureRoots(prefix: "/vendor-signature")
        let app = fixtureApp(
            name: "Widget",
            bundleID: "com.acme.widget",
            path: "/Applications/Widget.app"
        )
        let vendor = roots[.caches]!.appendingPathComponent("acme", isDirectory: true).path
        let product = "\(vendor)/widget"
        let added = "\(vendor)/widget-helper"
        var entries = emptyEntries(roots: roots)
        entries[roots[.caches]!.path] = [entry(vendor, directory: true)]
        entries[vendor] = [entry(product, directory: true)]
        let fileSystem = CountingResidualFileSystem(entries: entries)
        let counter = ResidualBuildCounter()
        let store = ResidualDiscoverySnapshotStore(builder: ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            fileSystem: fileSystem,
            ruleStore: emptyRuleStore(roots: roots),
            measurementProvider: CountingResidualMeasurementProvider(),
            buildDidStart: { counter.increment() }
        ))
        let catalog = InstalledApplicationCatalog(applications: [app])
        _ = try await store.snapshot(for: catalog)

        fileSystem.setEntries(
            [entry(product, directory: true), entry(added, directory: true)],
            at: vendor
        )
        fileSystem.setModificationNanoseconds(2, at: vendor)
        let refreshed = try await store.snapshot(for: catalog)

        #expect(counter.value == 2)
        #expect(refreshed.candidateFacts.contains { $0.path == added })

        fileSystem.setEntries([entry(product, directory: true)], at: vendor)
        fileSystem.setModificationNanoseconds(3, at: vendor)
        let removed = try await store.snapshot(for: catalog)
        #expect(counter.value == 3)
        #expect(!removed.candidateFacts.contains { $0.path == added })
    }

    @Test("a new catalog generation cancels and supersedes an in-flight snapshot build")
    func catalogGenerationRaceRejectsOldSnapshot() async throws {
        let roots = fixtureRoots(prefix: "/catalog-generation")
        let firstApp = fixtureApp(
            name: "First",
            bundleID: "com.acme.first",
            path: "/Applications/First.app"
        )
        let secondApp = fixtureApp(
            name: "Second",
            bundleID: "com.acme.second",
            path: "/Applications/Second.app"
        )
        let firstPath = roots[.caches]!.appendingPathComponent(firstApp.bundleID).path
        let secondPath = roots[.caches]!.appendingPathComponent(secondApp.bundleID).path
        var entries = emptyEntries(roots: roots)
        entries[roots[.caches]!.path] = [
            entry(firstPath, directory: true),
            entry(secondPath, directory: true),
        ]
        let measurements = GatedResidualMeasurementProvider()
        let store = ResidualDiscoverySnapshotStore(builder: ResidualDiscoverySnapshotBuilder(
            rootURLs: roots,
            fileSystem: CountingResidualFileSystem(entries: entries),
            ruleStore: emptyRuleStore(roots: roots),
            measurementProvider: measurements
        ))
        let firstCatalog = InstalledApplicationCatalog(applications: [firstApp])
        let secondCatalog = InstalledApplicationCatalog(applications: [secondApp])
        let stale = Task { try await store.snapshot(for: firstCatalog) }
        await measurements.waitUntilFirstCallStarts()

        let current = try await store.snapshot(for: secondCatalog)
        await measurements.releaseFirstCall()

        #expect(current.catalogGeneration == secondCatalog.generation)
        await #expect(throws: CancellationError.self) {
            _ = try await stale.value
        }
        #expect(await measurements.callCount == 2)
    }

    @Test("releasing a residual store cancels its detached build without a retain cycle")
    func releasingSnapshotStoreCancelsBuild() async throws {
        let roots = fixtureRoots(prefix: "/residual-lifecycle")
        let app = fixtureApp(
            name: "Foo",
            bundleID: "com.acme.foo",
            path: "/Applications/Foo.app"
        )
        let cache = roots[.caches]!.appendingPathComponent(app.bundleID).path
        var entries = emptyEntries(roots: roots)
        entries[roots[.caches]!.path] = [entry(cache, directory: true)]
        let measurements = GatedResidualMeasurementProvider()
        let weakStore = WeakResidualReference<ResidualDiscoverySnapshotStore>()
        let completion = ResidualCompletionFlag()

        do {
            let store = ResidualDiscoverySnapshotStore(builder: ResidualDiscoverySnapshotBuilder(
                rootURLs: roots,
                fileSystem: CountingResidualFileSystem(entries: entries),
                ruleStore: emptyRuleStore(roots: roots),
                measurementProvider: measurements
            ))
            weakStore.value = store
            let request = Task {
                try await store.snapshot(
                    for: InstalledApplicationCatalog(applications: [app])
                )
            }
            Task.detached {
                _ = await request.result
                await completion.markCompleted()
            }
            await measurements.waitUntilFirstCallStarts()
            request.cancel()
            #expect(await waitForResidualCompletion(completion))
        }

        await Task.yield()
        #expect(weakStore.value == nil)
        await measurements.releaseFirstCall()
        #expect(await waitForResidualMeasurementCancellation(measurements))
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

private func ruleStore(
    roots: [ApplicationAssociationRoot: URL],
    applications: [InstalledApp]
) -> ApplicationAssociationRuleStore {
    let applicationRules: [[String: Any]] = applications.map { app in
        [
            "bundleIdentifier": app.bundleID,
            "aliases": [],
            "paths": [[
                "root": "caches",
                "template": "rules/${appName}",
                "ownership": "exclusive",
            ]],
        ]
    }
    let object: [String: Any] = [
        "version": 1,
        "applications": applicationRules,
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

private func rawLaunchPlist(_ object: [String: Any]) -> Data {
    try! PropertyListSerialization.data(
        fromPropertyList: object,
        format: .binary,
        options: 0
    )
}

private final class CountingResidualFileSystem: ResidualDiscoveryFileSystem, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: [ResidualDirectoryEntry]]
    private let data: [String: Data]
    private let probeEntries: [String: ResidualDirectoryEntry]
    private var enumerationCounts: [String: Int] = [:]
    private var dataReadCounts: [String: Int] = [:]
    private var probeCounts: [String: Int] = [:]
    private var modificationNanoseconds: [String: Int64] = [:]
    private var identities: [String: (device: UInt64, inode: UInt64)] = [:]

    init(
        entries: [String: [ResidualDirectoryEntry]],
        data: [String: Data] = [:],
        probeEntries: [String: ResidualDirectoryEntry] = [:]
    ) {
        self.entries = entries
        self.data = data
        self.probeEntries = probeEntries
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

    func entry(at path: String) throws -> ResidualDirectoryEntry? {
        lock.lock()
        probeCounts[path, default: 0] += 1
        let value = probeEntries[path]
        lock.unlock()
        return value
    }

    func rootSignature(at path: String) -> ResidualRootSignature {
        lock.lock()
        let modification = modificationNanoseconds[path] ?? 1
        let identity = identities[path]
        lock.unlock()
        return ResidualRootSignature(
            path: path,
            exists: true,
            modificationNanoseconds: modification,
            device: identity?.device,
            inode: identity?.inode
        )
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

    func probeCount(at path: String) -> Int {
        lock.lock()
        let value = probeCounts[path] ?? 0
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

    func setIdentity(device: UInt64, inode: UInt64, at path: String) {
        lock.lock()
        identities[path] = (device, inode)
        lock.unlock()
    }

    func setEntries(_ value: [ResidualDirectoryEntry], at path: String) {
        lock.lock()
        entries[path] = value
        lock.unlock()
    }
}

private actor CountingResidualMeasurementProvider: ResidualPathMeasurementProviding {
    private let defaultMeasurement: ResidualPathMeasurement?
    private var measurements: [String: ResidualPathMeasurement] = [:]
    private(set) var callCount = 0
    private(set) var lastPlannedRoots: [String] = []

    init(
        defaultMeasurement: ResidualPathMeasurement? = ResidualPathMeasurement(
            allocatedBytes: 4_096,
            fileIdentity: FileIdentity(device: 1, inode: 1, kind: .directory)
        )
    ) {
        self.defaultMeasurement = defaultMeasurement
    }

    nonisolated func measurements(
        for facts: [ResidualCandidateFact],
        plannedRoots: [String]
    ) async -> ResidualMeasurementBatch {
        await record(plannedRoots: plannedRoots)
        var result: [String: ResidualPathMeasurement] = [:]
        for fact in facts {
            if let measurement = await measurement(at: fact.path) {
                result[fact.path] = measurement
            }
        }
        return ResidualMeasurementBatch(measurements: result)
    }

    func setMeasurement(_ measurement: ResidualPathMeasurement, at path: String) {
        measurements[path] = measurement
    }

    private func record(plannedRoots: [String]) {
        callCount += 1
        lastPlannedRoots = plannedRoots
    }

    private func measurement(at path: String) -> ResidualPathMeasurement? {
        measurements[path] ?? defaultMeasurement
    }
}

private struct SyntheticPhysicalMeasurementProvider: ResidualPathMeasurementProviding {
    let candidatePath: String
    let objectCount: Int
    let bytesPerObject: Int64

    func measurements(
        for facts: [ResidualCandidateFact],
        plannedRoots: [String]
    ) async -> ResidualMeasurementBatch {
        let identity = FileIdentity(device: 7, inode: 1, kind: .directory)
        return ResidualMeasurementBatch(
            measurements: [
                candidatePath: ResidualPathMeasurement(
                    allocatedBytes: Int64(objectCount) * bytesPerObject,
                    fileIdentity: identity,
                    physicalAccountingComplete: true
                )
            ],
            physicalObjects: (0..<objectCount).map { index in
                ResidualPhysicalObjectFact(
                    path: "\(candidatePath)/object-\(index)",
                    device: 7,
                    inode: UInt64(index + 10),
                    allocatedBytes: bytesPerObject,
                    linkCount: 1
                )
            }
        )
    }
}

private struct NonPhysicalSiblingMeasurementProvider: ResidualPathMeasurementProviding {
    let bytesPerItem: Int64

    func measurements(
        for facts: [ResidualCandidateFact],
        plannedRoots: [String]
    ) async -> ResidualMeasurementBatch {
        ResidualMeasurementBatch(measurements: Dictionary(uniqueKeysWithValues: facts
            .enumerated()
            .map { index, fact in
                (fact.path, ResidualPathMeasurement(
                    allocatedBytes: bytesPerItem,
                    fileIdentity: FileIdentity(
                        device: 17,
                        inode: UInt64(index + 1),
                        kind: .regularFile
                    )
                ))
            }))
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

private final class ResidualCanonicalizationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let watchedPath: String
    private let alternatingTargets: [String]
    private var callCount = 0

    init(watchedPath: String, alternatingTargets: [String]) {
        self.watchedPath = watchedPath
        self.alternatingTargets = alternatingTargets
    }

    func canonicalize(_ path: String) -> String {
        guard path == watchedPath else { return path }
        lock.lock()
        let index = callCount % alternatingTargets.count
        callCount += 1
        let target = alternatingTargets[index]
        lock.unlock()
        return target
    }

    var watchedPathCallCount: Int {
        lock.lock()
        let value = callCount
        lock.unlock()
        return value
    }
}

private actor GatedResidualMeasurementProvider: ResidualPathMeasurementProviding {
    private var firstCallStarted = false
    private var firstCallReleased = false
    private var firstCallCancellation = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var callCount = 0

    var firstCallObservedCancellation: Bool { firstCallCancellation }

    nonisolated func measurements(
        for facts: [ResidualCandidateFact],
        plannedRoots: [String]
    ) async -> ResidualMeasurementBatch {
        let result = await withTaskCancellationHandler {
            await measure(facts: facts)
        } onCancel: {
            Task { await self.markFirstCallCancelled() }
        }
        return ResidualMeasurementBatch(measurements: result)
    }

    private func measure(
        facts: [ResidualCandidateFact]
    ) async -> [String: ResidualPathMeasurement] {
        callCount += 1
        if callCount == 1 {
            firstCallStarted = true
            let waiters = startWaiters
            startWaiters.removeAll()
            waiters.forEach { $0.resume() }
            if !firstCallReleased {
                await withCheckedContinuation { continuation in
                    releaseWaiters.append(continuation)
                }
            }
            firstCallCancellation = firstCallCancellation || Task.isCancelled
        }
        return Dictionary(uniqueKeysWithValues: facts.map {
            ($0.path, ResidualPathMeasurement(
                allocatedBytes: 4_096,
                fileIdentity: FileIdentity(
                    device: 1,
                    inode: UInt64(bitPattern: Int64($0.path.hashValue)),
                    kind: $0.isDirectory ? .directory : .regularFile
                )
            ))
        })
    }

    func waitUntilFirstCallStarts() async {
        if firstCallStarted { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func releaseFirstCall() {
        firstCallReleased = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func markFirstCallCancelled() {
        firstCallCancellation = true
    }
}

private actor ResidualCompletionFlag {
    private var completed = false

    func markCompleted() { completed = true }
    var isCompleted: Bool { completed }
}

private func waitForResidualCompletion(
    _ completion: ResidualCompletionFlag,
    attempts: Int = 40
) async -> Bool {
    for _ in 0..<attempts {
        if await completion.isCompleted { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return await completion.isCompleted
}

private func waitForResidualMeasurementCancellation(
    _ measurements: GatedResidualMeasurementProvider,
    attempts: Int = 40
) async -> Bool {
    for _ in 0..<attempts {
        if await measurements.firstCallObservedCancellation { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return await measurements.firstCallObservedCancellation
}

private final class WeakResidualReference<Value: AnyObject>: @unchecked Sendable {
    weak var value: Value?
}
