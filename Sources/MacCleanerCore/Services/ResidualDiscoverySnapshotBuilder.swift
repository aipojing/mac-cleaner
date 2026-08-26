import Foundation

struct ResidualDirectoryEntry: Sendable, Equatable {
    let path: String
    let name: String
    let isDirectory: Bool

    init(path: String, name: String, isDirectory: Bool) {
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
    }
}

protocol ResidualDiscoveryFileSystem: Sendable {
    func directoryEntries(at path: String) throws -> [ResidualDirectoryEntry]
    func data(at path: String) -> Data?
    func rootSignature(at path: String) -> ResidualRootSignature
}

struct FileManagerResidualDiscoveryFileSystem: ResidualDiscoveryFileSystem {
    func directoryEntries(at path: String) throws -> [ResidualDirectoryEntry] {
        let urls = try FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: path, isDirectory: true),
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        )
        return urls.map { url in
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory)
                ?? false
            return ResidualDirectoryEntry(
                path: url.path,
                name: url.lastPathComponent,
                isDirectory: isDirectory
            )
        }.sorted { $0.path < $1.path }
    }

    func data(at path: String) -> Data? {
        FileManager.default.contents(atPath: path)
    }

    func rootSignature(at path: String) -> ResidualRootSignature {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else {
            return ResidualRootSignature(path: path, exists: false, modificationNanoseconds: 0)
        }
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return ResidualRootSignature(
            path: path,
            exists: true,
            modificationNanoseconds: Int64(modified * 1_000_000_000)
        )
    }
}

struct ResidualPathMeasurement: Sendable, Equatable {
    let allocatedBytes: Int64
    let fileIdentity: FileIdentity?

    init(allocatedBytes: Int64, fileIdentity: FileIdentity?) {
        self.allocatedBytes = allocatedBytes
        self.fileIdentity = fileIdentity
    }
}

protocol ResidualPathMeasurementProviding: Sendable {
    func measurements(
        for facts: [ResidualCandidateFact],
        plannedRoots: [String]
    ) async -> [String: ResidualPathMeasurement]
}

private struct SharedResidualPathMeasurementProvider: ResidualPathMeasurementProviding {
    func measurements(
        for facts: [ResidualCandidateFact],
        plannedRoots: [String]
    ) async -> [String: ResidualPathMeasurement] {
        guard !facts.isEmpty else { return [:] }
        let metadataIndex = FileMetadataIndex()
        let directoryPaths = Set(facts.filter(\.isDirectory).map(\.path))
        let directoryRoots = plannedRoots.filter(directoryPaths.contains)
        let traversalStore = TraversalSnapshotStore(roots: directoryRoots)

        return await withTaskGroup(
            of: (String, ResidualPathMeasurement).self,
            returning: [String: ResidualPathMeasurement].self
        ) { group in
            for fact in facts {
                group.addTask {
                    let metadata = try? await metadataIndex.metadata(at: fact.path)
                    let allocatedBytes: Int64
                    if fact.isDirectory {
                        let measurement = try? await traversalStore.measurement(at: fact.path)
                        allocatedBytes = measurement?.allocatedBytes ?? 0
                    } else {
                        allocatedBytes = metadata?.allocatedSize ?? 0
                    }
                    return (
                        fact.path,
                        ResidualPathMeasurement(
                            allocatedBytes: allocatedBytes,
                            fileIdentity: metadata?.identity
                        )
                    )
                }
            }

            var result: [String: ResidualPathMeasurement] = [:]
            for await (path, measurement) in group {
                result[path] = measurement
            }
            return result
        }
    }
}

public struct ResidualDiscoverySnapshotBuilder: Sendable {
    private struct DiscoveredFacts {
        var facts: [ResidualCandidateFact]
        var diagnostics: [ResidualDiscoveryDiagnostic]
        var rootEnumerationCounts: [ApplicationAssociationRoot: Int]
        var vendorEnumerationCounts: [ApplicationAssociationRoot: Int]
        var launchPlistParseCount: Int
    }

    private struct AssociationEvidence {
        let key: ApplicationCatalogKey
        let ownership: ResidualOwnership
        let evidence: ResidualEvidence
    }

    private struct AssociatedCandidate {
        let fact: ResidualCandidateFact
        var evidence: [AssociationEvidence]
    }

    private struct ReverseCatalog {
        let bundle: [String: [ApplicationCatalogKey]]
        let name: [String: [ApplicationCatalogKey]]
        let executable: [String: [ApplicationCatalogKey]]
        let vendor: [String: [ApplicationCatalogKey]]
        let product: [String: [ApplicationCatalogKey]]
        let appPath: [String: ApplicationCatalogKey]
    }

    private let rootURLs: [ApplicationAssociationRoot: URL]
    private let fileSystem: any ResidualDiscoveryFileSystem
    private let ruleStore: ApplicationAssociationRuleStore
    private let measurementProvider: any ResidualPathMeasurementProviding
    private let now: @Sendable () -> Date
    private let buildDidStart: @Sendable () -> Void
    private let canonicalize: @Sendable (String) -> String

    public init(homeDirectory: String = NSHomeDirectory()) {
        let roots = ApplicationAssociationRuleStore.defaultRootURLs(homeDirectory: homeDirectory)
        self.init(rootURLs: roots, ruleStore: ApplicationAssociationRuleStore(rootURLs: roots))
    }

    public init(
        rootURLs: [ApplicationAssociationRoot: URL],
        ruleStore: ApplicationAssociationRuleStore
    ) {
        self.init(
            rootURLs: rootURLs,
            fileSystem: FileManagerResidualDiscoveryFileSystem(),
            ruleStore: ruleStore,
            measurementProvider: SharedResidualPathMeasurementProvider()
        )
    }

    init(
        rootURLs: [ApplicationAssociationRoot: URL],
        fileSystem: any ResidualDiscoveryFileSystem,
        ruleStore: ApplicationAssociationRuleStore,
        measurementProvider: any ResidualPathMeasurementProviding,
        now: @escaping @Sendable () -> Date = { Date() },
        buildDidStart: @escaping @Sendable () -> Void = {},
        canonicalize: @escaping @Sendable (String) -> String = {
            URL(fileURLWithPath: $0).standardizedFileURL.path
        }
    ) {
        self.rootURLs = rootURLs
        self.fileSystem = fileSystem
        self.ruleStore = ruleStore
        self.measurementProvider = measurementProvider
        self.now = now
        self.buildDidStart = buildDidStart
        self.canonicalize = canonicalize
    }

    public func build(catalog: InstalledApplicationCatalog) async throws -> ResidualDiscoverySnapshot {
        buildDidStart()
        try Task.checkCancellation()
        let signatures = currentRootSignatures()
        let reverseCatalog = Self.makeReverseCatalog(catalog)
        var discovery = discoverFacts(reverseCatalog: reverseCatalog)
        try Task.checkCancellation()

        var associatedByPath: [String: AssociatedCandidate] = [:]
        for fact in discovery.facts {
            associatedByPath[fact.path] = AssociatedCandidate(fact: fact, evidence: [])
        }

        // Rules are bounded and keyed by bundle ID. Resolve them once per installed app,
        // then merge only paths that were present in the shallow candidate snapshot.
        for app in catalog.applications {
            let resolution = ruleStore.resolve(for: app)
            for resolved in resolution.paths {
                let path = canonicalize(resolved.path)
                guard var associated = associatedByPath[path] else { continue }
                associated.evidence.append(AssociationEvidence(
                    key: app.catalogKey,
                    ownership: resolved.ownership,
                    evidence: ResidualEvidence(
                        code: "rule.exact",
                        detail: "\(resolved.root.rawValue):\(resolved.path)"
                    )
                ))
                associatedByPath[path] = associated
            }
        }

        // Each fact reaches generic association exactly once. Reverse indexes avoid
        // application × candidate probing.
        var candidateAssociationCount = 0
        for fact in discovery.facts {
            candidateAssociationCount += 1
            guard var associated = associatedByPath[fact.path] else { continue }
            associated.evidence.append(contentsOf: Self.genericEvidence(
                for: fact,
                reverseCatalog: reverseCatalog
            ))
            associatedByPath[fact.path] = associated
        }

        let matched = associatedByPath.values
            .filter { !$0.evidence.isEmpty }
            .sorted { $0.fact.path < $1.fact.path }
        let plannedRoots = TraversalRootPlanner.minimalRoots(matched.map(\.fact.path))
        let measurements = await measurementProvider.measurements(
            for: matched.map(\.fact),
            plannedRoots: plannedRoots
        )
        try Task.checkCancellation()

        var grouped: [ApplicationCatalogKey: [ApplicationAssociationRoot: [ResidualItem]]] = [:]
        for associated in matched {
            let keys = Set(associated.evidence.map(\.key))
            guard !keys.isEmpty else { continue }
            let ownership = Self.mergedOwnership(
                evidence: associated.evidence.map(\.ownership),
                applicationCount: keys.count
            )
            let evidence = Self.stableEvidence(associated.evidence.map(\.evidence))
            let measurement = measurements[associated.fact.path]
            if measurement == nil {
                discovery.diagnostics.append(ResidualDiscoveryDiagnostic(
                    path: associated.fact.path,
                    reason: .measurementUnavailable,
                    detail: "共享测量未返回结果"
                ))
            }

            for key in keys {
                let item = ResidualItem(
                    path: associated.fact.path,
                    name: associated.fact.name,
                    size: measurement?.allocatedBytes ?? 0,
                    fileIdentity: measurement?.fileIdentity,
                    ownership: ownership,
                    associatedApplicationKeys: keys,
                    evidence: evidence
                )
                grouped[key, default: [:]][associated.fact.root, default: []].append(item)
            }
        }

        var residuals: [ApplicationCatalogKey: AppResidualFiles] = [:]
        for app in catalog.applications {
            let roots = grouped[app.catalogKey] ?? [:]
            residuals[app.catalogKey] = AppResidualFiles(groups: Self.makeGroups(roots))
        }

        let metrics = ResidualDiscoveryEnumerationMetrics(
            rootEnumerationCounts: discovery.rootEnumerationCounts,
            vendorEnumerationCounts: discovery.vendorEnumerationCounts,
            launchPlistParseCount: discovery.launchPlistParseCount,
            candidateAssociationCount: candidateAssociationCount,
            plannedTraversalRootCount: plannedRoots.count
        )
        return ResidualDiscoverySnapshot(
            residualsByApplicationKey: residuals,
            rootSignatures: signatures,
            catalogGeneration: catalog.generation,
            scannedAt: now(),
            enumerationMetrics: metrics,
            candidateFacts: discovery.facts,
            diagnostics: discovery.diagnostics.sorted {
                $0.path == $1.path
                    ? $0.reason.rawValue < $1.reason.rawValue
                    : $0.path < $1.path
            }
        )
    }

    func currentRootSignatures() -> [ApplicationAssociationRoot: ResidualRootSignature] {
        var result: [ApplicationAssociationRoot: ResidualRootSignature] = [:]
        for root in ApplicationAssociationRoot.allCases {
            guard let rootURL = rootURLs[root] else { continue }
            result[root] = fileSystem.rootSignature(at: rootURL.path)
        }
        return result
    }

    private func discoverFacts(reverseCatalog: ReverseCatalog) -> DiscoveredFacts {
        let vendorRoots: Set<ApplicationAssociationRoot> = [.applicationSupport, .caches, .logs]
        var facts: [ResidualCandidateFact] = []
        var diagnostics: [ResidualDiscoveryDiagnostic] = []
        var rootCounts: [ApplicationAssociationRoot: Int] = [:]
        var vendorCounts: [ApplicationAssociationRoot: Int] = [:]
        var launchParseCount = 0

        for root in ApplicationAssociationRoot.allCases {
            guard let rootURL = rootURLs[root] else { continue }
            rootCounts[root, default: 0] += 1
            let directEntries: [ResidualDirectoryEntry]
            do {
                directEntries = try fileSystem.directoryEntries(at: rootURL.path)
            } catch {
                diagnostics.append(ResidualDiscoveryDiagnostic(
                    path: rootURL.path,
                    reason: .unreadableRoot,
                    detail: String(describing: error)
                ))
                continue
            }

            let sortedEntries = directEntries.sorted { $0.path < $1.path }
            for entry in sortedEntries {
                facts.append(makeFact(
                    entry: entry,
                    root: root,
                    depth: .direct,
                    launchParseCount: &launchParseCount,
                    diagnostics: &diagnostics
                ))
            }

            guard vendorRoots.contains(root) else { continue }
            for entry in sortedEntries where entry.isDirectory {
                let token = InstalledApplicationCatalog.normalizedToken(entry.name)
                guard reverseCatalog.vendor[token] != nil else { continue }
                vendorCounts[root, default: 0] += 1
                do {
                    let children = try fileSystem.directoryEntries(at: entry.path)
                    facts.append(contentsOf: children.sorted { $0.path < $1.path }.map {
                        makeFact(
                            entry: $0,
                            root: root,
                            depth: .vendorProduct,
                            launchParseCount: &launchParseCount,
                            diagnostics: &diagnostics
                        )
                    })
                } catch {
                    diagnostics.append(ResidualDiscoveryDiagnostic(
                        path: entry.path,
                        reason: .unreadableVendorDirectory,
                        detail: String(describing: error)
                    ))
                }
            }
        }

        // A physical path is one candidate even if overlapping configured roots expose it.
        var uniqueByPath: [String: ResidualCandidateFact] = [:]
        for fact in facts {
            let canonicalPath = canonicalize(fact.path)
            let canonicalFact = ResidualCandidateFact(
                root: fact.root,
                path: canonicalPath,
                name: fact.name,
                isDirectory: fact.isDirectory,
                depth: fact.depth,
                launchPlistState: fact.launchPlistState,
                launchMetadata: fact.launchMetadata
            )
            if let existing = uniqueByPath[canonicalPath] {
                if Self.rootOrder(canonicalFact.root) < Self.rootOrder(existing.root) {
                    uniqueByPath[canonicalPath] = canonicalFact
                }
            } else {
                uniqueByPath[canonicalPath] = canonicalFact
            }
        }
        return DiscoveredFacts(
            facts: uniqueByPath.values.sorted { lhs, rhs in
                lhs.path == rhs.path
                    ? Self.rootOrder(lhs.root) < Self.rootOrder(rhs.root)
                    : lhs.path < rhs.path
            },
            diagnostics: diagnostics,
            rootEnumerationCounts: rootCounts,
            vendorEnumerationCounts: vendorCounts,
            launchPlistParseCount: launchParseCount
        )
    }

    private func makeFact(
        entry: ResidualDirectoryEntry,
        root: ApplicationAssociationRoot,
        depth: ResidualCandidateDepth,
        launchParseCount: inout Int,
        diagnostics: inout [ResidualDiscoveryDiagnostic]
    ) -> ResidualCandidateFact {
        guard root == .launchAgents || root == .launchDaemons,
              !entry.isDirectory,
              entry.name.lowercased().hasSuffix(".plist")
        else {
            return ResidualCandidateFact(
                root: root,
                path: entry.path,
                name: entry.name,
                isDirectory: entry.isDirectory,
                depth: depth
            )
        }

        launchParseCount += 1
        guard let data = fileSystem.data(at: entry.path) else {
            diagnostics.append(ResidualDiscoveryDiagnostic(
                path: entry.path,
                reason: .unreadableLaunchPlist,
                detail: "无法读取 plist"
            ))
            return ResidualCandidateFact(
                root: root,
                path: entry.path,
                name: entry.name,
                isDirectory: false,
                depth: depth,
                launchPlistState: .unreadable
            )
        }
        guard let object = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        ) as? [String: Any] else {
            diagnostics.append(ResidualDiscoveryDiagnostic(
                path: entry.path,
                reason: .invalidLaunchPlist,
                detail: "plist 不是有效 dictionary"
            ))
            return ResidualCandidateFact(
                root: root,
                path: entry.path,
                name: entry.name,
                isDirectory: false,
                depth: depth,
                launchPlistState: .invalid
            )
        }
        return ResidualCandidateFact(
            root: root,
            path: entry.path,
            name: entry.name,
            isDirectory: false,
            depth: depth,
            launchPlistState: .parsed,
            launchMetadata: ResidualLaunchMetadata(
                label: object["Label"] as? String,
                program: object["Program"] as? String,
                programArguments: object["ProgramArguments"] as? [String] ?? []
            )
        )
    }

    private static func makeReverseCatalog(_ catalog: InstalledApplicationCatalog) -> ReverseCatalog {
        var vendor: [String: [ApplicationCatalogKey]] = [:]
        var product: [String: [ApplicationCatalogKey]] = [:]
        var appPath: [String: ApplicationCatalogKey] = [:]
        for app in catalog.applications {
            if let token = app.vendorToken.map(InstalledApplicationCatalog.normalizedToken),
               !token.isEmpty {
                vendor[token, default: []].append(app.catalogKey)
            }
            if let token = app.productToken.map(InstalledApplicationCatalog.normalizedToken),
               !token.isEmpty {
                product[token, default: []].append(app.catalogKey)
            }
            appPath[TraversalRootPlanner.normalized(app.catalogKey.canonicalPath)] = app.catalogKey
        }
        return ReverseCatalog(
            bundle: catalog.byBundleIdentifier,
            name: catalog.byNormalizedName,
            executable: catalog.byExecutableName,
            vendor: vendor,
            product: product,
            appPath: appPath
        )
    }

    private static func genericEvidence(
        for fact: ResidualCandidateFact,
        reverseCatalog: ReverseCatalog
    ) -> [AssociationEvidence] {
        if fact.root == .launchAgents || fact.root == .launchDaemons {
            return launchEvidence(for: fact, reverseCatalog: reverseCatalog)
        }

        let stem = fact.isDirectory
            ? fact.name
            : AppResidualMatcher.filenameStem(fact.name)
        var result: [AssociationEvidence] = []
        let bundleStem: String
        if fact.root == .groupContainers, fact.name.hasPrefix("group.") {
            bundleStem = String(fact.name.dropFirst("group.".count))
        } else {
            bundleStem = stem
        }
        for bundleID in AppResidualMatcher.boundaryPrefixes(of: bundleStem) {
            guard let keys = reverseCatalog.bundle[bundleID] else { continue }
            let ownership: ResidualOwnership = fact.root == .groupContainers ? .shared : .exclusive
            result.append(contentsOf: keys.map {
                AssociationEvidence(
                    key: $0,
                    ownership: ownership,
                    evidence: ResidualEvidence(
                        code: "bundle.boundary",
                        detail: "\(fact.root.rawValue):\(bundleID)"
                    )
                )
            })
        }

        let heuristicTokens = AppResidualMatcher.boundaryPrefixes(of: stem)
            .map(InstalledApplicationCatalog.normalizedToken)
        var heuristicKeys: Set<ApplicationCatalogKey> = []
        for token in heuristicTokens {
            heuristicKeys.formUnion(reverseCatalog.name[token] ?? [])
            heuristicKeys.formUnion(reverseCatalog.executable[token] ?? [])
            heuristicKeys.formUnion(reverseCatalog.product[token] ?? [])
        }
        if fact.depth == .vendorProduct {
            let vendorName = (fact.path as NSString).deletingLastPathComponent
                as NSString
            let vendorToken = InstalledApplicationCatalog.normalizedToken(vendorName.lastPathComponent)
            let vendorKeys = Set(reverseCatalog.vendor[vendorToken] ?? [])
            if !vendorKeys.isEmpty {
                heuristicKeys = heuristicKeys.intersection(vendorKeys)
            }
        }
        result.append(contentsOf: heuristicKeys.map {
            AssociationEvidence(
                key: $0,
                ownership: .heuristic,
                evidence: ResidualEvidence(
                    code: "name.vendor-product",
                    detail: "\(fact.root.rawValue):\(fact.name)"
                )
            )
        })
        return result
    }

    private static func launchEvidence(
        for fact: ResidualCandidateFact,
        reverseCatalog: ReverseCatalog
    ) -> [AssociationEvidence] {
        guard fact.launchPlistState == .parsed, let metadata = fact.launchMetadata else {
            let stem = AppResidualMatcher.filenameStem(fact.name)
            return AppResidualMatcher.boundaryPrefixes(of: stem).flatMap { bundleID in
                (reverseCatalog.bundle[bundleID] ?? []).map {
                    AssociationEvidence(
                        key: $0,
                        ownership: .unknown,
                        evidence: ResidualEvidence(
                            code: "launch.unreadable-filename",
                            detail: fact.name
                        )
                    )
                }
            }
        }

        var result: [AssociationEvidence] = []
        if let label = metadata.label {
            for bundleID in AppResidualMatcher.boundaryPrefixes(of: label) {
                result.append(contentsOf: (reverseCatalog.bundle[bundleID] ?? []).map {
                    AssociationEvidence(
                        key: $0,
                        ownership: .exclusive,
                        evidence: ResidualEvidence(code: "launch.label", detail: label)
                    )
                })
            }
        }

        let programPaths = (metadata.program.map { [$0] } ?? [])
            + metadata.programArguments
        for programPath in programPaths {
            guard let appPath = AppResidualMatcher.containingApplicationBundlePath(programPath),
                  let key = reverseCatalog.appPath[TraversalRootPlanner.normalized(appPath)]
            else { continue }
            result.append(AssociationEvidence(
                key: key,
                ownership: .exclusive,
                evidence: ResidualEvidence(code: "launch.program", detail: programPath)
            ))
        }
        return result
    }

    private static func mergedOwnership(
        evidence: [ResidualOwnership],
        applicationCount: Int
    ) -> ResidualOwnership {
        if applicationCount > 1 { return .shared }
        return evidence.max { ownershipRank($0) < ownershipRank($1) } ?? .unknown
    }

    private static func ownershipRank(_ ownership: ResidualOwnership) -> Int {
        switch ownership {
        case .exclusive: 0
        case .heuristic: 1
        case .shared: 2
        case .unknown: 3
        }
    }

    private static func stableEvidence(_ evidence: [ResidualEvidence]) -> [ResidualEvidence] {
        Array(Set(evidence)).sorted {
            $0.code == $1.code ? $0.detail < $1.detail : $0.code < $1.code
        }
    }

    private static func makeGroups(
        _ roots: [ApplicationAssociationRoot: [ResidualItem]]
    ) -> [ResidualGroup] {
        let diagnosticRoots: Set<ApplicationAssociationRoot> = [
            .userDiagnosticReports,
            .systemDiagnosticReports,
        ]
        var result: [ResidualGroup] = []
        var diagnosticItems: [ResidualItem] = []
        for root in ApplicationAssociationRoot.allCases {
            let items = (roots[root] ?? []).sorted { $0.path < $1.path }
            guard !items.isEmpty else { continue }
            if diagnosticRoots.contains(root) {
                diagnosticItems.append(contentsOf: items)
            } else {
                let descriptor = groupDescriptor(root)
                result.append(ResidualGroup(id: descriptor.id, label: descriptor.label, items: items))
            }
        }
        if !diagnosticItems.isEmpty {
            result.append(ResidualGroup(
                id: "crash-reports",
                label: "Crash Reports",
                items: diagnosticItems.sorted { $0.path < $1.path }
            ))
        }
        return result
    }

    private static func groupDescriptor(
        _ root: ApplicationAssociationRoot
    ) -> (id: String, label: String) {
        switch root {
        case .applicationSupport: ("app-support", "Application Support")
        case .caches: ("caches", "Caches")
        case .logs: ("logs", "Logs")
        case .preferences: ("preferences", "Preferences")
        case .launchAgents: ("launch-agents", "LaunchAgents")
        case .launchDaemons: ("launch-daemons", "LaunchDaemons")
        case .savedApplicationState: ("saved-state", "Saved Application State")
        case .containers: ("containers", "Containers")
        case .groupContainers: ("group-containers", "Group Containers")
        case .applicationScripts: ("app-scripts", "Application Scripts")
        case .httpStorages: ("http-storages", "HTTPStorages")
        case .webKit: ("webkit", "WebKit")
        case .userDiagnosticReports, .systemDiagnosticReports: ("crash-reports", "Crash Reports")
        }
    }

    private static func rootOrder(_ root: ApplicationAssociationRoot) -> Int {
        ApplicationAssociationRoot.allCases.firstIndex(of: root) ?? .max
    }
}

public actor ResidualDiscoverySnapshotStore {
    private struct Building {
        let id: UUID
        let generation: UUID
        let signatures: [ApplicationAssociationRoot: ResidualRootSignature]
        let task: Task<ResidualDiscoverySnapshot, Error>
    }

    private let builder: ResidualDiscoverySnapshotBuilder
    private var cached: ResidualDiscoverySnapshot?
    private var building: Building?

    public init(builder: ResidualDiscoverySnapshotBuilder = ResidualDiscoverySnapshotBuilder()) {
        self.builder = builder
    }

    public func snapshot(
        for catalog: InstalledApplicationCatalog
    ) async throws -> ResidualDiscoverySnapshot {
        let signatures = builder.currentRootSignatures()
        if let cached,
           cached.catalogGeneration == catalog.generation,
           cached.rootSignatures == signatures {
            return cached
        }
        if let building,
           building.generation == catalog.generation,
           building.signatures == signatures {
            return try await building.task.value
        }

        building?.task.cancel()
        cached = nil
        let builder = self.builder
        let buildingID = UUID()
        let task = Task { try await builder.build(catalog: catalog) }
        building = Building(
            id: buildingID,
            generation: catalog.generation,
            signatures: signatures,
            task: task
        )
        do {
            let snapshot = try await task.value
            guard building?.id == buildingID else { throw CancellationError() }
            cached = snapshot
            building = nil
            return snapshot
        } catch {
            if building?.id == buildingID { building = nil }
            throw error
        }
    }

    public func refresh() {
        building?.task.cancel()
        building = nil
        cached = nil
    }

    public func uninstallDidComplete() {
        refresh()
    }
}
