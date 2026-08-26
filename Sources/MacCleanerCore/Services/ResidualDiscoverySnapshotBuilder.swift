import Darwin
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
    func entry(at path: String) throws -> ResidualDirectoryEntry?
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

    func entry(at path: String) throws -> ResidualDirectoryEntry? {
        var value = stat()
        guard lstat(path, &value) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return ResidualDirectoryEntry(
            path: path,
            name: (path as NSString).lastPathComponent,
            isDirectory: value.st_mode & S_IFMT == S_IFDIR
        )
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
    let completed: Bool
    let physicalAllocations: [ResidualPhysicalAllocation]

    init(
        allocatedBytes: Int64,
        fileIdentity: FileIdentity?,
        completed: Bool = true,
        physicalAllocations: [ResidualPhysicalAllocation] = []
    ) {
        self.allocatedBytes = allocatedBytes
        self.fileIdentity = fileIdentity
        self.completed = completed
        self.physicalAllocations = physicalAllocations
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
        let directoryRoots = Set(plannedRoots)
        let traversalStore = TraversalSnapshotStore(roots: plannedRoots)
        var factsByRoot: [String: [ResidualCandidateFact]] = [:]
        var unrootedDirectories: [ResidualCandidateFact] = []
        for fact in facts where fact.isDirectory {
            if let root = Self.coveringRoot(for: fact.path, roots: directoryRoots) {
                factsByRoot[root, default: []].append(fact)
            } else {
                unrootedDirectories.append(fact)
            }
        }

        return await withTaskGroup(
            of: [String: ResidualPathMeasurement].self,
            returning: [String: ResidualPathMeasurement].self
        ) { group in
            for (root, rootFacts) in factsByRoot {
                group.addTask {
                    guard let snapshot = try? await traversalStore.snapshotForDeclaredRoot(root)
                    else {
                        return Dictionary(uniqueKeysWithValues: rootFacts.map {
                            ($0.path, ResidualPathMeasurement(
                                allocatedBytes: 0,
                                fileIdentity: nil,
                                completed: false
                            ))
                        })
                    }
                    return Self.directoryMeasurements(rootFacts, snapshot: snapshot)
                }
            }
            if !unrootedDirectories.isEmpty {
                group.addTask {
                    Dictionary(uniqueKeysWithValues: unrootedDirectories.map {
                        ($0.path, ResidualPathMeasurement(
                            allocatedBytes: 0,
                            fileIdentity: nil,
                            completed: false
                        ))
                    })
                }
            }
            for fact in facts where !fact.isDirectory {
                group.addTask {
                    let metadata = try? await metadataIndex.metadata(at: fact.path)
                    return [fact.path: ResidualPathMeasurement(
                            allocatedBytes: metadata?.allocatedSize ?? 0,
                            fileIdentity: metadata?.identity,
                            completed: metadata != nil,
                            physicalAllocations: metadata.map {
                                [ResidualPhysicalAllocation(
                                    path: $0.path,
                                    identity: $0.identity,
                                    allocatedBytes: $0.allocatedSize,
                                    linkCount: $0.linkCount
                                )]
                            } ?? []
                        )]
                }
            }

            var result: [String: ResidualPathMeasurement] = [:]
            for await batch in group {
                result.merge(batch) { _, replacement in replacement }
            }
            return result
        }
    }

    private static func directoryMeasurements(
        _ facts: [ResidualCandidateFact],
        snapshot: TraversalSnapshot
    ) -> [String: ResidualPathMeasurement] {
        let candidatePaths = Set(facts.map(\.path))
        var allocationsByPath = Dictionary(
            uniqueKeysWithValues: candidatePaths.map { ($0, [ResidualPhysicalAllocation]()) }
        )
        for record in snapshot.objectRecords {
            let allocation = ResidualPhysicalAllocation(
                path: record.path,
                identity: record.identity,
                allocatedBytes: record.allocatedBytes,
                linkCount: record.linkCount
            )
            var ancestor = record.path
            while TraversalRootPlanner.contains(snapshot.root, path: ancestor) {
                if candidatePaths.contains(ancestor) {
                    allocationsByPath[ancestor, default: []].append(allocation)
                }
                if ancestor == snapshot.root { break }
                let parent = (ancestor as NSString).deletingLastPathComponent
                guard parent != ancestor, !parent.isEmpty else { break }
                ancestor = parent
            }
        }

        return Dictionary(uniqueKeysWithValues: facts.map { fact in
            let directoryMeasurement = snapshot.measurement(at: fact.path)
            let completed = directoryMeasurement?.completed == true
            let allocations = completed ? allocationsByPath[fact.path] ?? [] : []
            return (fact.path, ResidualPathMeasurement(
                allocatedBytes: completed ? uniqueAllocatedBytes(in: allocations) : 0,
                fileIdentity: completed ? snapshot.identities[fact.path] : nil,
                completed: completed,
                physicalAllocations: allocations
            ))
        })
    }

    private static func coveringRoot(for path: String, roots: Set<String>) -> String? {
        var candidate = TraversalRootPlanner.normalized(path)
        while true {
            if roots.contains(candidate) { return candidate }
            let parent = (candidate as NSString).deletingLastPathComponent
            guard parent != candidate, !parent.isEmpty else { return nil }
            candidate = parent
        }
    }

    private static func uniqueAllocatedBytes(
        in allocations: [ResidualPhysicalAllocation]
    ) -> Int64 {
        var sizes: [FileIdentity: Int64] = [:]
        for allocation in allocations {
            sizes[allocation.identity] = max(
                sizes[allocation.identity] ?? 0,
                allocation.allocatedBytes
            )
        }
        return sizes.values.reduce(0, +)
    }
}

public struct ResidualDiscoverySnapshotBuilder: Sendable {
    private struct DiscoveredFacts {
        var facts: [ResidualCandidateFact]
        var diagnostics: [ResidualDiscoveryDiagnostic]
        var rootEnumerationCounts: [ApplicationAssociationRoot: Int]
        var vendorEnumerationCounts: [ApplicationAssociationRoot: Int]
        var launchPlistParseCount: Int
        var vendorSignatures: [ResidualRootSignature]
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
        let appPaths: [(path: String, key: ApplicationCatalogKey)]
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

    package init(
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
            URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path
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

        var ruleEvidenceByPath: [String: [AssociationEvidence]] = [:]
        var ruleRootByPath: [String: ApplicationAssociationRoot] = [:]
        for app in catalog.applications {
            let resolution = ruleStore.resolve(for: app)
            for resolved in resolution.paths {
                let path = canonicalize(resolved.path)
                ruleEvidenceByPath[path, default: []].append(AssociationEvidence(
                    key: app.catalogKey,
                    ownership: resolved.ownership,
                    evidence: ResidualEvidence(
                        code: "rule.exact",
                        detail: "\(resolved.root.rawValue):\(resolved.path)"
                    )
                ))
                if let existing = ruleRootByPath[path] {
                    if Self.rootOrder(resolved.root) < Self.rootOrder(existing) {
                        ruleRootByPath[path] = resolved.root
                    }
                } else {
                    ruleRootByPath[path] = resolved.root
                }
            }
        }

        var factByPath = Dictionary(uniqueKeysWithValues: discovery.facts.map { ($0.path, $0) })
        var rulePathProbeCount = 0
        for path in ruleEvidenceByPath.keys.sorted() where factByPath[path] == nil {
            rulePathProbeCount += 1
            do {
                guard let entry = try fileSystem.entry(at: path),
                      let root = ruleRootByPath[path] else { continue }
                factByPath[path] = makeFact(
                    entry: ResidualDirectoryEntry(
                        path: path,
                        name: entry.name,
                        isDirectory: entry.isDirectory
                    ),
                    root: root,
                    depth: .direct,
                    launchParseCount: &discovery.launchPlistParseCount,
                    diagnostics: &discovery.diagnostics
                )
            } catch {
                discovery.diagnostics.append(ResidualDiscoveryDiagnostic(
                    path: path,
                    reason: .unreadableRulePath,
                    detail: String(describing: error)
                ))
            }
        }
        discovery.facts = factByPath.values.sorted { $0.path < $1.path }

        var associatedByPath: [String: AssociatedCandidate] = [:]
        for fact in discovery.facts {
            associatedByPath[fact.path] = AssociatedCandidate(fact: fact, evidence: [])
        }

        // 规则展开是 Task 2 已完成 canonical pin 的有界精确路径。浅层枚举看不到
        // 的路径只做一次 lstat 类型探测，不枚举父目录，也不递归。
        for (path, evidence) in ruleEvidenceByPath {
            guard var associated = associatedByPath[path] else { continue }
            associated.evidence.append(contentsOf: evidence)
            associatedByPath[path] = associated
        }

        // Each fact reaches generic association exactly once. Reverse indexes avoid
        // application × candidate probing.
        var candidateAssociationCount = 0
        for fact in discovery.facts {
            candidateAssociationCount += 1
            guard var associated = associatedByPath[fact.path] else { continue }
            associated.evidence.append(contentsOf: Self.genericEvidence(
                for: fact,
                reverseCatalog: reverseCatalog,
                canonicalize: canonicalize
            ))
            associatedByPath[fact.path] = associated
        }

        let matched = associatedByPath.values
            .filter { !$0.evidence.isEmpty }
            .sorted { $0.fact.path < $1.fact.path }
        let plannedRoots = TraversalRootPlanner.minimalRoots(
            matched.filter(\.fact.isDirectory).map(\.fact.path)
        )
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
            let measurementIsComplete = measurement?.completed == true
            let measurementEvidence = ResidualEvidence(
                code: "measurement.unavailable",
                detail: "物理计量未完整完成"
            )
            let stableEvidence = measurementIsComplete
                ? evidence
                : Self.stableEvidence(evidence + [measurementEvidence])
            if !measurementIsComplete {
                discovery.diagnostics.append(ResidualDiscoveryDiagnostic(
                    path: associated.fact.path,
                    reason: .measurementUnavailable,
                    detail: measurementEvidence.detail
                ))
            }

            for key in keys {
                let item = ResidualItem(
                    path: associated.fact.path,
                    name: associated.fact.name,
                    size: measurementIsComplete ? measurement?.allocatedBytes ?? 0 : 0,
                    fileIdentity: measurementIsComplete ? measurement?.fileIdentity : nil,
                    ownership: ownership,
                    associatedApplicationKeys: keys,
                    evidence: stableEvidence,
                    physicalAllocations: measurementIsComplete
                        ? measurement?.physicalAllocations ?? []
                        : []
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
            plannedTraversalRootCount: plannedRoots.count,
            rulePathProbeCount: rulePathProbeCount
        )
        return ResidualDiscoverySnapshot(
            residualsByApplicationKey: residuals,
            rootSignatures: signatures,
            vendorSignatures: discovery.vendorSignatures,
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

    func signaturesMatch(_ snapshot: ResidualDiscoverySnapshot) -> Bool {
        guard currentRootSignatures() == snapshot.rootSignatures else { return false }
        let currentVendorSignatures = snapshot.vendorSignatures.map {
            fileSystem.rootSignature(at: $0.path)
        }.sorted { $0.path < $1.path }
        return currentVendorSignatures == snapshot.vendorSignatures
    }

    private func discoverFacts(reverseCatalog: ReverseCatalog) -> DiscoveredFacts {
        let vendorRoots: Set<ApplicationAssociationRoot> = [.applicationSupport, .caches, .logs]
        var facts: [ResidualCandidateFact] = []
        var diagnostics: [ResidualDiscoveryDiagnostic] = []
        var rootCounts: [ApplicationAssociationRoot: Int] = [:]
        var vendorCounts: [ApplicationAssociationRoot: Int] = [:]
        var launchParseCount = 0
        var vendorSignatures: [String: ResidualRootSignature] = [:]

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
                vendorSignatures[entry.path] = fileSystem.rootSignature(at: entry.path)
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
            launchPlistParseCount: launchParseCount,
            vendorSignatures: vendorSignatures.values.sorted { $0.path < $1.path }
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
        var bundle: [String: [ApplicationCatalogKey]] = [:]
        var vendor: [String: [ApplicationCatalogKey]] = [:]
        var product: [String: [ApplicationCatalogKey]] = [:]
        var appPaths: [(path: String, key: ApplicationCatalogKey)] = []
        for app in catalog.applications {
            bundle[normalizedBundleIdentifier(app.bundleID), default: []].append(app.catalogKey)
            if let token = app.vendorToken.map(InstalledApplicationCatalog.normalizedToken),
               !token.isEmpty {
                vendor[token, default: []].append(app.catalogKey)
            }
            if let token = app.productToken.map(InstalledApplicationCatalog.normalizedToken),
               !token.isEmpty {
                product[token, default: []].append(app.catalogKey)
            }
            appPaths.append((
                path: TraversalRootPlanner.normalized(app.catalogKey.canonicalPath),
                key: app.catalogKey
            ))
        }
        return ReverseCatalog(
            bundle: bundle,
            name: catalog.byNormalizedName,
            executable: catalog.byExecutableName,
            vendor: vendor,
            product: product,
            appPaths: appPaths.sorted {
                $0.path.count == $1.path.count ? $0.path < $1.path : $0.path.count > $1.path.count
            }
        )
    }

    private static func genericEvidence(
        for fact: ResidualCandidateFact,
        reverseCatalog: ReverseCatalog,
        canonicalize: @Sendable (String) -> String
    ) -> [AssociationEvidence] {
        if fact.root == .launchAgents || fact.root == .launchDaemons {
            return launchEvidence(
                for: fact,
                reverseCatalog: reverseCatalog,
                canonicalize: canonicalize
            )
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
        let normalizedStem = normalizedBundleIdentifier(bundleStem)
        if let keys = reverseCatalog.bundle[normalizedStem] {
            let ownership: ResidualOwnership = fact.root == .groupContainers ? .shared : .exclusive
            result.append(contentsOf: keys.map {
                AssociationEvidence(
                    key: $0,
                    ownership: ownership,
                    evidence: ResidualEvidence(
                        code: "bundle.exact",
                        detail: "\(fact.root.rawValue):\(bundleStem)"
                    )
                )
            })
        } else {
            let matchedPrefixes = AppResidualMatcher.boundaryPrefixes(of: bundleStem)
                .dropFirst()
                .map(normalizedBundleIdentifier)
                .filter(isReliableHeuristicToken)
                .filter { reverseCatalog.bundle[$0] != nil }
            if let longestLength = matchedPrefixes.map(\.count).max() {
                for bundleID in Set(matchedPrefixes.filter { $0.count == longestLength }) {
                    result.append(contentsOf: (reverseCatalog.bundle[bundleID] ?? []).map {
                        AssociationEvidence(
                            key: $0,
                            ownership: .heuristic,
                            evidence: ResidualEvidence(
                                code: "bundle.boundary",
                                detail: "\(fact.root.rawValue):\(bundleID)"
                            )
                        )
                    })
                }
            }
        }

        let heuristicTokens = AppResidualMatcher.boundaryPrefixes(of: stem)
            .map(InstalledApplicationCatalog.normalizedToken)
            .filter(isReliableHeuristicToken)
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
        reverseCatalog: ReverseCatalog,
        canonicalize: @Sendable (String) -> String
    ) -> [AssociationEvidence] {
        guard fact.launchPlistState == .parsed, let metadata = fact.launchMetadata else {
            let stem = AppResidualMatcher.filenameStem(fact.name)
            return AppResidualMatcher.boundaryPrefixes(of: stem).flatMap { bundleID in
                (reverseCatalog.bundle[normalizedBundleIdentifier(bundleID)] ?? []).map {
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
            let normalizedLabel = normalizedBundleIdentifier(label)
            if let keys = reverseCatalog.bundle[normalizedLabel] {
                result.append(contentsOf: keys.map {
                    AssociationEvidence(
                        key: $0,
                        ownership: .exclusive,
                        evidence: ResidualEvidence(code: "launch.label", detail: label)
                    )
                })
            } else {
                let prefixes = AppResidualMatcher.boundaryPrefixes(of: label)
                    .dropFirst()
                    .map(normalizedBundleIdentifier)
                    .filter(isReliableHeuristicToken)
                    .filter { reverseCatalog.bundle[$0] != nil }
                if let longestLength = prefixes.map(\.count).max() {
                    for bundleID in Set(prefixes.filter { $0.count == longestLength }) {
                        result.append(contentsOf: (reverseCatalog.bundle[bundleID] ?? []).map {
                            AssociationEvidence(
                                key: $0,
                                ownership: .heuristic,
                                evidence: ResidualEvidence(
                                    code: "launch.label-boundary",
                                    detail: label
                                )
                            )
                        })
                    }
                }
            }
        }

        let declaredProgram = metadata.program?.trimmingCharacters(in: .whitespacesAndNewlines)
        let programPath = declaredProgram?.isEmpty == false
            ? declaredProgram
            : metadata.programArguments.first
        if let programPath,
           (programPath as NSString).isAbsolutePath {
            let canonicalProgram = canonicalize(programPath)
            for appPath in reverseCatalog.appPaths where
                TraversalRootPlanner.contains(appPath.path, path: canonicalProgram) {
                result.append(AssociationEvidence(
                    key: appPath.key,
                    ownership: .exclusive,
                    evidence: ResidualEvidence(code: "launch.program", detail: programPath)
                ))
            }
        }
        return result
    }

    private static func mergedOwnership(
        evidence: [ResidualOwnership],
        applicationCount: Int
    ) -> ResidualOwnership {
        if applicationCount > 1 { return .shared }
        if evidence.contains(.shared) { return .shared }
        if evidence.contains(.exclusive) { return .exclusive }
        if evidence.contains(.unknown) { return .unknown }
        return evidence.contains(.heuristic) ? .heuristic : .unknown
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

    private static func normalizedBundleIdentifier(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .lowercased(with: Locale(identifier: "en_US_POSIX"))
    }

    private static func isReliableHeuristicToken(_ value: String) -> Bool {
        value.unicodeScalars.filter(CharacterSet.alphanumerics.contains).count >= 3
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

    deinit {
        building?.task.cancel()
    }

    public func snapshot(
        for catalog: InstalledApplicationCatalog
    ) async throws -> ResidualDiscoverySnapshot {
        try Task.checkCancellation()
        let signatures = builder.currentRootSignatures()
        if let cached,
           cached.catalogGeneration == catalog.generation,
           cached.rootSignatures == signatures,
           builder.signaturesMatch(cached) {
            return cached
        }
        if let building,
           building.generation == catalog.generation,
           building.signatures == signatures {
            return try await finish(
                task: building.task,
                buildID: building.id,
                generation: catalog.generation
            )
        }

        building?.task.cancel()
        cached = nil
        let builder = self.builder
        let buildingID = UUID()
        let task = Task.detached { try await builder.build(catalog: catalog) }
        building = Building(
            id: buildingID,
            generation: catalog.generation,
            signatures: signatures,
            task: task
        )
        return try await finish(
            task: task,
            buildID: buildingID,
            generation: catalog.generation
        )
    }

    public func refresh() {
        building?.task.cancel()
        building = nil
        cached = nil
    }

    public func uninstallDidComplete() {
        refresh()
    }

    private func finish(
        task: Task<ResidualDiscoverySnapshot, Error>,
        buildID: UUID,
        generation: UUID
    ) async throws -> ResidualDiscoverySnapshot {
        do {
            let snapshot = try await Self.waitForSharedBuild(task)
            try Task.checkCancellation()
            guard snapshot.catalogGeneration == generation,
                  builder.signaturesMatch(snapshot) else {
                if building?.id == buildID {
                    building = nil
                    cached = nil
                }
                throw CancellationError()
            }
            let isCurrentBuild = building?.id == buildID
            let isCommittedBuild = cached?.catalogGeneration == snapshot.catalogGeneration
                && cached?.rootSignatures == snapshot.rootSignatures
                && cached?.vendorSignatures == snapshot.vendorSignatures
            guard isCurrentBuild || isCommittedBuild else {
                throw CancellationError()
            }
            if isCurrentBuild {
                cached = snapshot
                building = nil
            }
            return snapshot
        } catch {
            if !Task.isCancelled, building?.id == buildID {
                building = nil
            }
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    private nonisolated static func waitForSharedBuild(
        _ task: Task<ResidualDiscoverySnapshot, Error>
    ) async throws -> ResidualDiscoverySnapshot {
        let waiter = ResidualBuildWaiter<ResidualDiscoverySnapshot>()
        return try await withTaskCancellationHandler {
            try await waiter.value(of: task)
        } onCancel: {
            waiter.cancel()
        }
    }
}

private final class ResidualBuildWaiter<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Result<Value, Error>, Never>?
    private var result: Result<Value, Error>?

    func value(of task: Task<Value, Error>) async throws -> Value {
        Task.detached { [self] in
            complete(await task.result)
        }
        let result = await withCheckedContinuation { continuation in
            install(continuation)
        }
        return try result.get()
    }

    func cancel() {
        complete(.failure(CancellationError()))
    }

    private func install(
        _ continuation: CheckedContinuation<Result<Value, Error>, Never>
    ) {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(returning: result)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    private func complete(_ result: Result<Value, Error>) {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return
        }
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: result)
    }
}
