import Darwin
import Foundation

enum ResidualStablePathOrdering {
    static func materialized(_ value: String) -> String {
        String(decoding: value.utf8, as: UTF8.self)
    }

    static func precedes(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }
}

package struct ResidualDirectoryEntry: Sendable, Equatable {
    let path: String
    let name: String
    let isDirectory: Bool

    package init(path: String, name: String, isDirectory: Bool) {
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
    }
}

package protocol ResidualDiscoveryFileSystem: Sendable {
    func directoryEntries(at path: String) throws -> [ResidualDirectoryEntry]
    func entry(at path: String) throws -> ResidualDirectoryEntry?
    func data(at path: String) -> Data?
    func rootSignature(at path: String) -> ResidualRootSignature
}

struct FileManagerResidualDiscoveryFileSystem: ResidualDiscoveryFileSystem {
    func directoryEntries(at path: String) throws -> [ResidualDirectoryEntry] {
        let operationalRoot = TraversalRootPlanner.normalized(path)
        let urls = try FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: path, isDirectory: true),
            includingPropertiesForKeys: [],
            options: []
        )
        return urls.compactMap { url in
            let operationalPath = TraversalRootPlanner.normalized(url.path)
            guard Self.isDirectChild(operationalPath, of: operationalRoot) else { return nil }
            var value = stat()
            guard lstat(operationalPath, &value) == 0 else { return nil }
            return ResidualDirectoryEntry(
                path: operationalPath,
                name: (operationalPath as NSString).lastPathComponent,
                isDirectory: value.st_mode & S_IFMT == S_IFDIR
            )
        }.sorted { ResidualStablePathOrdering.precedes($0.path, $1.path) }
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

    private static func isDirectChild(_ path: String, of root: String) -> Bool {
        guard TraversalRootPlanner.contains(root, path: path), path != root else { return false }
        return (path as NSString).deletingLastPathComponent == root
    }
}

package struct ResidualPathMeasurement: Sendable, Equatable {
    let allocatedBytes: Int64
    let fileIdentity: FileIdentity?
    let completed: Bool
    let physicalAccountingComplete: Bool

    package init(
        allocatedBytes: Int64,
        fileIdentity: FileIdentity?,
        completed: Bool = true,
        physicalAccountingComplete: Bool = false
    ) {
        self.allocatedBytes = allocatedBytes
        self.fileIdentity = fileIdentity
        self.completed = completed
        self.physicalAccountingComplete = physicalAccountingComplete
    }
}

package struct ResidualPhysicalObjectFact: Sendable, Equatable {
    let path: String
    let device: UInt64
    let inode: UInt64
    let allocatedBytes: Int64
    let linkCount: UInt64
}

private struct ResidualPhysicalObjectKey: Hashable {
    let device: UInt64
    let inode: UInt64
}

package struct ResidualMeasurementBatch: Sendable, Equatable {
    let measurements: [String: ResidualPathMeasurement]
    let physicalObjects: [ResidualPhysicalObjectFact]

    package init(
        measurements: [String: ResidualPathMeasurement],
        physicalObjects: [ResidualPhysicalObjectFact] = []
    ) {
        self.measurements = measurements
        self.physicalObjects = physicalObjects
    }
}

package protocol ResidualPathMeasurementProviding: Sendable {
    func measurements(
        for facts: [ResidualCandidateFact],
        plannedRoots: [String]
    ) async -> ResidualMeasurementBatch
}

struct SharedResidualPathMeasurementProvider: ResidualPathMeasurementProviding {
    func measurements(
        for facts: [ResidualCandidateFact],
        plannedRoots: [String]
    ) async -> ResidualMeasurementBatch {
        guard !facts.isEmpty else { return ResidualMeasurementBatch(measurements: [:]) }
        let metadataIndex = FileMetadataIndex()
        let directoryRoots = Set(plannedRoots)
        let traversalStore = TraversalSnapshotStore(
            roots: plannedRoots,
            builder: TraversalSnapshotBuilder(
                objectAccounting: .residualPhysicalObjects
            )
        )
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
            of: ResidualMeasurementBatch.self,
            returning: ResidualMeasurementBatch.self
        ) { group in
            for (root, rootFacts) in factsByRoot {
                group.addTask {
                    guard let snapshot = try? await traversalStore.snapshotForDeclaredRoot(root)
                    else {
                        return ResidualMeasurementBatch(measurements: Dictionary(uniqueKeysWithValues: rootFacts.map {
                            ($0.path, ResidualPathMeasurement(
                                allocatedBytes: 0,
                                fileIdentity: nil,
                                completed: false
                            ))
                        }))
                    }
                    return ResidualMeasurementBatch(
                        measurements: Self.directoryMeasurements(rootFacts, snapshot: snapshot),
                        physicalObjects: snapshot.objectRecords.map {
                            ResidualPhysicalObjectFact(
                                path: $0.path,
                                device: $0.device,
                                inode: $0.inode,
                                allocatedBytes: $0.allocatedBytes,
                                linkCount: $0.linkCount
                            )
                        }
                    )
                }
            }
            if !unrootedDirectories.isEmpty {
                group.addTask {
                    ResidualMeasurementBatch(measurements: Dictionary(uniqueKeysWithValues: unrootedDirectories.map {
                        ($0.path, ResidualPathMeasurement(
                            allocatedBytes: 0,
                            fileIdentity: nil,
                            completed: false
                        ))
                    }))
                }
            }
            for fact in facts where !fact.isDirectory {
                group.addTask {
                    let metadata = try? await metadataIndex.metadata(at: fact.path)
                    return ResidualMeasurementBatch(
                        measurements: [fact.path: ResidualPathMeasurement(
                            allocatedBytes: metadata?.allocatedSize ?? 0,
                            fileIdentity: metadata?.identity,
                            completed: metadata != nil,
                            physicalAccountingComplete: metadata != nil
                        )],
                        physicalObjects: metadata.map {
                            [ResidualPhysicalObjectFact(
                                path: $0.path,
                                device: $0.identity.device,
                                inode: $0.identity.inode,
                                allocatedBytes: $0.allocatedSize,
                                linkCount: $0.linkCount
                            )]
                        } ?? []
                    )
                }
            }

            var result: [String: ResidualPathMeasurement] = [:]
            var physicalObjects: [ResidualPhysicalObjectFact] = []
            for await batch in group {
                result.merge(batch.measurements) { _, replacement in replacement }
                physicalObjects.append(contentsOf: batch.physicalObjects)
            }
            return ResidualMeasurementBatch(
                measurements: result,
                physicalObjects: physicalObjects
            )
        }
    }

    private static func directoryMeasurements(
        _ facts: [ResidualCandidateFact],
        snapshot: TraversalSnapshot
    ) -> [String: ResidualPathMeasurement] {
        let candidatePaths = Set(facts.map(\.path))
        var objectSizesByPath = Dictionary(
            uniqueKeysWithValues: candidatePaths.map { ($0, [ResidualPhysicalObjectKey: Int64]()) }
        )
        for record in snapshot.objectRecords {
            let objectKey = ResidualPhysicalObjectKey(
                device: record.device,
                inode: record.inode
            )
            for ancestor in candidateAncestors(
                of: record.path,
                root: snapshot.root,
                candidatePaths: candidatePaths
            ) {
                let known = objectSizesByPath[ancestor]?[objectKey] ?? 0
                objectSizesByPath[ancestor, default: [:]][objectKey] = max(known, record.allocatedBytes)
            }
        }

        return Dictionary(uniqueKeysWithValues: facts.map { fact in
            let directoryMeasurement = snapshot.measurement(at: fact.path)
            let completed = directoryMeasurement?.completed == true
            let objectSizes = completed ? objectSizesByPath[fact.path] ?? [:] : [:]
            return (fact.path, ResidualPathMeasurement(
                allocatedBytes: completed ? objectSizes.values.reduce(0, +) : 0,
                fileIdentity: completed ? snapshot.identities[fact.path] : nil,
                completed: completed,
                physicalAccountingComplete: completed && snapshot.objectAccountingEnabled
            ))
        })
    }

    /// Candidate directories that are `path` itself or one of its ancestors, up to `root`.
    /// Traversal records are already spelled under the snapshot root, so the common case is a
    /// plain prefix walk; only paths spelled differently pay for path normalization.
    static func candidateAncestors(
        of path: String,
        root: String,
        candidatePaths: Set<String>
    ) -> [String] {
        // Traversal paths arrive as bridged NSStrings; byte views of native copies keep the walk
        // free of per-character bridging and Unicode normalization.
        var nativePath = path
        nativePath.makeContiguousUTF8()
        var nativeRoot = root
        nativeRoot.makeContiguousUTF8()
        let rootLength = nativeRoot.utf8.count
        let pathBytes = nativePath.utf8
        let slashByte = UInt8(ascii: "/")
        let isUnderRoot = pathBytes.starts(with: nativeRoot.utf8)
            && (pathBytes.count == rootLength
                || pathBytes[pathBytes.index(pathBytes.startIndex, offsetBy: rootLength)] == slashByte)
        guard nativeRoot != "/", !nativeRoot.hasSuffix("/"), isUnderRoot else {
            return normalizedCandidateAncestors(of: path, root: root, candidatePaths: candidatePaths)
        }
        var matches: [String] = []
        var ancestor = nativePath[...]
        while true {
            let spelled = String(ancestor)
            if candidatePaths.contains(spelled) { matches.append(spelled) }
            guard ancestor.utf8.count > rootLength,
                  let slash = ancestor.utf8.lastIndex(of: slashByte)
            else { break }
            ancestor = ancestor[..<slash]
        }
        return matches
    }

    private static func normalizedCandidateAncestors(
        of path: String,
        root: String,
        candidatePaths: Set<String>
    ) -> [String] {
        var matches: [String] = []
        var ancestor = path
        while TraversalRootPlanner.contains(root, path: ancestor) {
            if candidatePaths.contains(ancestor) { matches.append(ancestor) }
            if ancestor == root { break }
            let parent = (ancestor as NSString).deletingLastPathComponent
            guard parent != ancestor, !parent.isEmpty else { break }
            ancestor = parent
        }
        return matches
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

}

/// Union of the values attached to a path and to every ancestor of it.
/// Results are cached per directory, so objects sharing a directory cost two lookups each
/// instead of one lookup per path component.
struct ResidualAncestorLookup<Value: Hashable> {
    private let valuesByPath: [String: Set<Value>]
    private var inheritedByDirectory: [String: Set<Value>] = [:]

    init(valuesByPath: [String: Set<Value>]) {
        self.valuesByPath = valuesByPath
    }

    mutating func values(coveringObjectAt path: String) -> Set<Value> {
        let normalized = Self.normalized(path)
        let inherited = inheritedValues(forDirectory: Self.parent(of: normalized))
        guard let own = valuesByPath[normalized] else { return inherited }
        return inherited.union(own)
    }

    private mutating func inheritedValues(forDirectory directory: String?) -> Set<Value> {
        guard let directory else { return [] }
        if let cached = inheritedByDirectory[directory] { return cached }
        var result = inheritedValues(forDirectory: Self.parent(of: directory))
        if let own = valuesByPath[directory] { result.formUnion(own) }
        inheritedByDirectory[directory] = result
        return result
    }

    /// `standardizingPath` only when the spelling could actually change.
    static func normalized(_ path: String) -> String {
        var native = path
        native.makeContiguousUTF8()
        return isCanonicalSpelling(native) ? native : TraversalRootPlanner.normalized(native)
    }

    static func isCanonicalSpelling(_ path: String) -> Bool {
        let bytes = path.utf8
        let slash = UInt8(ascii: "/")
        let dot = UInt8(ascii: ".")
        guard bytes.first == slash, !path.hasPrefix("/private/") else { return false }
        guard bytes.count > 1 else { return true }
        var componentLength = 0
        var componentIsDots = true
        for byte in bytes.dropFirst() {
            if byte == slash {
                if componentLength == 0 || (componentIsDots && componentLength <= 2) { return false }
                componentLength = 0
                componentIsDots = true
            } else {
                componentLength += 1
                componentIsDots = componentIsDots && byte == dot
            }
        }
        return componentLength > 0 && !(componentIsDots && componentLength <= 2)
    }

    static func parent(of path: String) -> String? {
        let bytes = path.utf8
        guard bytes.count > 1, let slash = bytes.lastIndex(of: UInt8(ascii: "/")) else { return nil }
        return slash == bytes.startIndex ? "/" : String(path[..<slash])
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

    private struct PublishedGroupKey: Hashable {
        let id: String
        let order: Int
    }

    private struct PhysicalMembership: Hashable {
        let applicationKey: ApplicationCatalogKey
        let group: PublishedGroupKey
        let selectable: Bool
    }

    private struct ObjectKey: Hashable {
        let device: UInt64
        let inode: UInt64
    }

    private struct GroupSizeSummary {
        var totalSize: Int64 = 0
        var reclaimableSize: Int64 = 0
    }

    private struct AppSizeSummary {
        var totalSize: Int64 = 0
        var reclaimableSize: Int64 = 0
        var groups: [String: GroupSizeSummary] = [:]
    }

    private struct FallbackPublicationItem {
        let root: ApplicationAssociationRoot
        let item: ResidualItem
    }

    private struct PublishedResiduals {
        let residuals: AppResidualFiles
        let itemAggregationCount: Int
    }

    private struct PublishedGroupDraft {
        let id: String
        let label: String
        var items: [ResidualItem]
    }

    private struct ReverseCatalog {
        let bundle: [String: [ApplicationCatalogKey]]
        let name: [String: [ApplicationCatalogKey]]
        let executable: [String: [ApplicationCatalogKey]]
        let vendor: [String: [ApplicationCatalogKey]]
        let product: [String: [ApplicationCatalogKey]]
        let appPaths: [String: [ApplicationCatalogKey]]
        /// Compact name / executable / product spellings, for versioned vendor subdirectories.
        let compactProductNames: [String: Set<ApplicationCatalogKey>]
        /// Compact app names only.
        let compactNames: [String: Set<ApplicationCatalogKey>]
        /// Compact executable names and product tokens.
        let compactIdentifiers: [String: Set<ApplicationCatalogKey>]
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

    package init(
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
        let reverseCatalog = Self.makeReverseCatalog(catalog, canonicalize: canonicalize)
        var discovery = discoverFacts(reverseCatalog: reverseCatalog)
        try Task.checkCancellation()

        var ruleEvidenceByPath: [String: [AssociationEvidence]] = [:]
        var ruleRootByPath: [String: ApplicationAssociationRoot] = [:]
        for app in catalog.applications {
            let resolution = ruleStore.resolve(for: app)
            for resolved in resolution.paths {
                let path = ResidualStablePathOrdering.materialized(canonicalize(resolved.path))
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
        for path in ruleEvidenceByPath.keys.sorted(by: ResidualStablePathOrdering.precedes)
        where factByPath[path] == nil {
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
        discovery.facts = factByPath.values.sorted {
            ResidualStablePathOrdering.precedes($0.path, $1.path)
        }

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
        var launchAppPathLookupCount = 0
        for fact in discovery.facts {
            candidateAssociationCount += 1
            guard var associated = associatedByPath[fact.path] else { continue }
            associated.evidence.append(contentsOf: Self.genericEvidence(
                for: fact,
                reverseCatalog: reverseCatalog,
                canonicalize: canonicalize,
                launchAppPathLookupCount: &launchAppPathLookupCount
            ))
            associatedByPath[fact.path] = associated
        }

        let matched = associatedByPath.values
            .filter { !$0.evidence.isEmpty }
            .sorted { ResidualStablePathOrdering.precedes($0.fact.path, $1.fact.path) }
        let plannedRoots = TraversalRootPlanner.minimalRoots(
            matched.filter(\.fact.isDirectory).map(\.fact.path)
        )
        let measurementBatch = await measurementProvider.measurements(
            for: matched.map(\.fact),
            plannedRoots: plannedRoots
        )
        let measurements = measurementBatch.measurements
        try Task.checkCancellation()

        var grouped: [ApplicationCatalogKey: [ApplicationAssociationRoot: [ResidualItem]]] = [:]
        var physicalMembershipsByPath: [String: Set<PhysicalMembership>] = [:]
        var fallbackItemsByApplication: [ApplicationCatalogKey: [FallbackPublicationItem]] = [:]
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
                    evidence: stableEvidence
                )
                grouped[key, default: [:]][associated.fact.root, default: []].append(item)
                if measurementIsComplete,
                   measurement?.physicalAccountingComplete == true {
                    let descriptor = Self.groupDescriptor(associated.fact.root)
                    physicalMembershipsByPath[associated.fact.path, default: []].insert(
                        PhysicalMembership(
                            applicationKey: key,
                            group: PublishedGroupKey(
                                id: descriptor.id,
                                order: Self.rootOrder(associated.fact.root)
                            ),
                            selectable: item.canBulkSelect
                        )
                    )
                } else {
                    fallbackItemsByApplication[key, default: []].append(
                        FallbackPublicationItem(root: associated.fact.root, item: item)
                    )
                }
            }
        }

        let physicalSummaries = Self.physicalSizeSummaries(
            objects: measurementBatch.physicalObjects,
            membershipsByCandidatePath: physicalMembershipsByPath
        )
        var residuals: [ApplicationCatalogKey: AppResidualFiles] = [:]
        var publicationItemAggregationCount = 0
        for app in catalog.applications {
            let roots = grouped[app.catalogKey] ?? [:]
            let published = Self.makePublishedResiduals(
                roots: roots,
                physicalSummary: physicalSummaries[app.catalogKey] ?? AppSizeSummary(),
                fallbackSummary: Self.fallbackSizeSummary(
                    fallbackItemsByApplication[app.catalogKey] ?? []
                )
            )
            residuals[app.catalogKey] = published.residuals
            publicationItemAggregationCount += published.itemAggregationCount
        }

        let metrics = ResidualDiscoveryEnumerationMetrics(
            rootEnumerationCounts: discovery.rootEnumerationCounts,
            vendorEnumerationCounts: discovery.vendorEnumerationCounts,
            launchPlistParseCount: discovery.launchPlistParseCount,
            launchAppPathLookupCount: launchAppPathLookupCount,
            candidateAssociationCount: candidateAssociationCount,
            plannedTraversalRootCount: plannedRoots.count,
            rulePathProbeCount: rulePathProbeCount,
            physicalObjectAggregationCount: measurementBatch.physicalObjects.count,
            bootstrapSummaryItemScanCount: 0,
            publicationItemAggregationCount: publicationItemAggregationCount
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
                    : ResidualStablePathOrdering.precedes($0.path, $1.path)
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
        }.sorted { ResidualStablePathOrdering.precedes($0.path, $1.path) }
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

            let sourceRoot = ResidualStablePathOrdering.materialized(
                TraversalRootPlanner.normalized(rootURL.path)
            )
            let sortedEntries = directEntries.compactMap {
                Self.scopedOperationalEntry($0, sourceRoot: sourceRoot)
            }.sorted { ResidualStablePathOrdering.precedes($0.path, $1.path) }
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
                        .compactMap { Self.scopedOperationalEntry($0, sourceRoot: entry.path) }
                    facts.append(contentsOf: children.sorted {
                        ResidualStablePathOrdering.precedes($0.path, $1.path)
                    }.map {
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

        // Generic discovery keeps the no-follow operational path. Canonical lookup is
        // reserved for rule paths and launch program ownership; it must never retarget
        // the path later measured or offered for deletion.
        var uniqueByPath: [String: ResidualCandidateFact] = [:]
        for fact in facts {
            if let existing = uniqueByPath[fact.path] {
                if Self.rootOrder(fact.root) < Self.rootOrder(existing.root) {
                    uniqueByPath[fact.path] = fact
                }
            } else {
                uniqueByPath[fact.path] = fact
            }
        }
        return DiscoveredFacts(
            facts: uniqueByPath.values.sorted { lhs, rhs in
                lhs.path == rhs.path
                    ? Self.rootOrder(lhs.root) < Self.rootOrder(rhs.root)
                    : ResidualStablePathOrdering.precedes(lhs.path, rhs.path)
            },
            diagnostics: diagnostics,
            rootEnumerationCounts: rootCounts,
            vendorEnumerationCounts: vendorCounts,
            launchPlistParseCount: launchParseCount,
            vendorSignatures: vendorSignatures.values.sorted {
                ResidualStablePathOrdering.precedes($0.path, $1.path)
            }
        )
    }

    private static func scopedOperationalEntry(
        _ entry: ResidualDirectoryEntry,
        sourceRoot: String
    ) -> ResidualDirectoryEntry? {
        let path = ResidualStablePathOrdering.materialized(
            TraversalRootPlanner.normalized(entry.path)
        )
        let parent = ResidualStablePathOrdering.materialized(
            (path as NSString).deletingLastPathComponent
        )
        guard path != sourceRoot, parent == sourceRoot else {
            return nil
        }
        return ResidualDirectoryEntry(
            path: path,
            name: ResidualStablePathOrdering.materialized((path as NSString).lastPathComponent),
            isDirectory: entry.isDirectory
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

        let program: String?
        if let rawProgram = object["Program"] {
            guard let value = rawProgram as? String else {
                return invalidLaunchFact(
                    entry: entry,
                    root: root,
                    depth: depth,
                    detail: "Program 必须为 String",
                    diagnostics: &diagnostics
                )
            }
            program = value
        } else {
            program = nil
        }

        let programArguments: [String]
        if let rawArguments = object["ProgramArguments"] {
            guard let values = rawArguments as? [String], !values.isEmpty else {
                return invalidLaunchFact(
                    entry: entry,
                    root: root,
                    depth: depth,
                    detail: "ProgramArguments 必须为非空 String 数组",
                    diagnostics: &diagnostics
                )
            }
            programArguments = values
        } else {
            programArguments = []
        }

        let label: String?
        if let rawLabel = object["Label"] {
            guard let value = rawLabel as? String else {
                return invalidLaunchFact(
                    entry: entry,
                    root: root,
                    depth: depth,
                    detail: "Label 必须为 String",
                    diagnostics: &diagnostics
                )
            }
            label = value
        } else {
            label = nil
        }
        return ResidualCandidateFact(
            root: root,
            path: entry.path,
            name: entry.name,
            isDirectory: false,
            depth: depth,
            launchPlistState: .parsed,
            launchMetadata: ResidualLaunchMetadata(
                label: label,
                program: program,
                programArguments: programArguments
            )
        )
    }

    private func invalidLaunchFact(
        entry: ResidualDirectoryEntry,
        root: ApplicationAssociationRoot,
        depth: ResidualCandidateDepth,
        detail: String,
        diagnostics: inout [ResidualDiscoveryDiagnostic]
    ) -> ResidualCandidateFact {
        diagnostics.append(ResidualDiscoveryDiagnostic(
            path: entry.path,
            reason: .invalidLaunchPlist,
            detail: detail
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

    private static func makeReverseCatalog(
        _ catalog: InstalledApplicationCatalog,
        canonicalize: @Sendable (String) -> String
    ) -> ReverseCatalog {
        var bundle: [String: [ApplicationCatalogKey]] = [:]
        var vendor: [String: [ApplicationCatalogKey]] = [:]
        var product: [String: [ApplicationCatalogKey]] = [:]
        var appPaths: [String: [ApplicationCatalogKey]] = [:]
        var compactProductNames: [String: Set<ApplicationCatalogKey>] = [:]
        var compactNames: [String: Set<ApplicationCatalogKey>] = [:]
        var compactIdentifiers: [String: Set<ApplicationCatalogKey>] = [:]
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
            let appPath = ResidualStablePathOrdering.materialized(
                TraversalRootPlanner.normalized(canonicalize(app.catalogKey.canonicalPath))
            )
            appPaths[appPath, default: []].append(app.catalogKey)
            for organization in InstalledApp.organizationTokens(bundleIdentifier: app.bundleID) {
                vendor[organization, default: []].append(app.catalogKey)
            }
            let compactName = ResidualVersionedProductName.compact(app.name)
            if compactName.count >= ResidualVersionedProductName.minimumLength {
                compactNames[compactName, default: []].insert(app.catalogKey)
            }
            for identifier in [app.executableName, app.productToken].compactMap({ $0 })
                .map(ResidualVersionedProductName.compact)
            where identifier.count >= ResidualVersionedProductName.minimumLength {
                compactIdentifiers[identifier, default: []].insert(app.catalogKey)
            }
            for spelling in [app.name, app.executableName, app.productToken].compactMap({ $0 }) {
                let compact = ResidualVersionedProductName.compact(spelling)
                guard compact.count >= ResidualVersionedProductName.minimumLength else { continue }
                compactProductNames[compact, default: []].insert(app.catalogKey)
            }
        }
        return ReverseCatalog(
            bundle: bundle,
            name: catalog.byNormalizedName,
            executable: catalog.byExecutableName,
            vendor: vendor,
            product: product,
            appPaths: appPaths,
            compactProductNames: compactProductNames,
            compactNames: compactNames,
            compactIdentifiers: compactIdentifiers
        )
    }

    private static func genericEvidence(
        for fact: ResidualCandidateFact,
        reverseCatalog: ReverseCatalog,
        canonicalize: @Sendable (String) -> String,
        launchAppPathLookupCount: inout Int
    ) -> [AssociationEvidence] {
        if fact.root == .launchAgents || fact.root == .launchDaemons {
            return launchEvidence(
                for: fact,
                reverseCatalog: reverseCatalog,
                canonicalize: canonicalize,
                launchAppPathLookupCount: &launchAppPathLookupCount
            )
        }

        let stem = associationStem(for: fact)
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

        let heuristicKeys = Self.heuristicKeys(
            for: fact,
            stem: stem,
            reverseCatalog: reverseCatalog,
            alreadyIdentified: Set(result.map(\.key))
        )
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

    private static func heuristicKeys(
        for fact: ResidualCandidateFact,
        stem: String,
        reverseCatalog: ReverseCatalog,
        alreadyIdentified: Set<ApplicationCatalogKey>
    ) -> Set<ApplicationCatalogKey> {
        var heuristicTokens = [InstalledApplicationCatalog.normalizedToken(stem)]
        if fact.root == .userDiagnosticReports || fact.root == .systemDiagnosticReports,
           let separator = stem.firstIndex(of: "_") {
            heuristicTokens.append(InstalledApplicationCatalog.normalizedToken(
                String(stem[..<separator])
            ))
        }
        heuristicTokens = Array(Set(heuristicTokens.filter(isReliableHeuristicToken)))
        var nameKeys: Set<ApplicationCatalogKey> = []
        var otherKeys: Set<ApplicationCatalogKey> = []
        for token in heuristicTokens {
            nameKeys.formUnion(reverseCatalog.name[token] ?? [])
            otherKeys.formUnion(reverseCatalog.executable[token] ?? [])
            otherKeys.formUnion(reverseCatalog.product[token] ?? [])
        }
        // "HBuilder X" for HBuilderX, "t3code-v2" for an app whose executable is t3code.
        let compactSpellings = [
            ResidualVersionedProductName.compact(stem),
            ResidualVersionedProductName.compactStemWithoutVersion(stem),
        ].compactMap { $0 }.filter { $0.count >= ResidualVersionedProductName.minimumLength }
        for spelling in compactSpellings {
            nameKeys.formUnion(reverseCatalog.compactNames[spelling] ?? [])
            otherKeys.formUnion(reverseCatalog.compactIdentifiers[spelling] ?? [])
        }
        // `com.prect.NavicatPremium.Launcher`: another vendor prefix, the app's name as a component.
        for component in stem.split(separator: ".").map({ ResidualVersionedProductName.compact(String($0)) })
        where component.count >= ResidualVersionedProductName.minimumComponentLength {
            // Weaker than bundle-identifier evidence: never added on top of it.
            otherKeys.formUnion((reverseCatalog.compactNames[component] ?? []).subtracting(alreadyIdentified))
        }
        // An app actually named like the directory outranks apps that merely ship an
        // executable or product token with that spelling (a URL-handler helper named `claude`).
        var heuristicKeys = nameKeys.isEmpty ? otherKeys : nameKeys

        guard fact.depth == .vendorProduct else { return heuristicKeys }
        let vendorName = ((fact.path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        let vendorToken = InstalledApplicationCatalog.normalizedToken(vendorName)
        let vendorKeys = Set(reverseCatalog.vendor[vendorToken] ?? [])
        guard !vendorKeys.isEmpty else { return heuristicKeys }
        heuristicKeys = nameKeys.union(otherKeys).intersection(vendorKeys)
        // `JetBrains/IntelliJIdea2026.1`: a per-version directory of one of this vendor's apps.
        if let versionless = ResidualVersionedProductName.compactStemWithoutVersion(fact.name) {
            heuristicKeys.formUnion(
                (reverseCatalog.compactProductNames[versionless] ?? []).intersection(vendorKeys)
            )
        }
        return heuristicKeys
    }

    private static func associationStem(for fact: ResidualCandidateFact) -> String {
        if fact.isDirectory { return fact.name }
        switch fact.root {
        case .applicationSupport, .caches, .containers, .groupContainers,
             .applicationScripts, .httpStorages, .webKit:
            // These roots use directory-style bundle identifiers. A no-follow
            // symlink is operationally a file object, but its name must retain
            // every bundle-ID component instead of treating `.foo` as an extension.
            return fact.name
        case .logs, .preferences, .launchAgents, .launchDaemons,
             .savedApplicationState, .userDiagnosticReports, .systemDiagnosticReports:
            return AppResidualMatcher.filenameStem(fact.name)
        }
    }

    private static func launchEvidence(
        for fact: ResidualCandidateFact,
        reverseCatalog: ReverseCatalog,
        canonicalize: @Sendable (String) -> String,
        launchAppPathLookupCount: inout Int
    ) -> [AssociationEvidence] {
        guard fact.launchPlistState == .parsed, let metadata = fact.launchMetadata else {
            let stem = AppResidualMatcher.filenameStem(fact.name)
            let evidenceCode = fact.launchPlistState == .invalid
                ? "launch.invalid-filename"
                : "launch.unreadable-filename"
            return AppResidualMatcher.boundaryPrefixes(of: stem).flatMap { bundleID in
                (reverseCatalog.bundle[normalizedBundleIdentifier(bundleID)] ?? []).map {
                    AssociationEvidence(
                        key: $0,
                        ownership: .unknown,
                        evidence: ResidualEvidence(
                            code: evidenceCode,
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

        let programPath: String?
        if let declaredProgram = metadata.program {
            let trimmed = declaredProgram.trimmingCharacters(in: .whitespacesAndNewlines)
            programPath = trimmed.isEmpty ? nil : trimmed
        } else {
            programPath = metadata.programArguments.first
        }
        if let programPath,
           (programPath as NSString).isAbsolutePath {
            let canonicalProgram = canonicalize(programPath)
            for appPath in applicationBundleAncestorPaths(canonicalProgram) {
                launchAppPathLookupCount += 1
                result.append(contentsOf: (reverseCatalog.appPaths[appPath] ?? []).map {
                    AssociationEvidence(
                        key: $0,
                        ownership: .exclusive,
                        evidence: ResidualEvidence(code: "launch.program", detail: programPath)
                    )
                })
            }
        }
        return result
    }

    private static func applicationBundleAncestorPaths(_ path: String) -> [String] {
        let components = (TraversalRootPlanner.normalized(path) as NSString).pathComponents
        return components.indices.compactMap { index in
            guard components[index].lowercased().hasSuffix(".app") else { return nil }
            return NSString.path(withComponents: Array(components.prefix(through: index)))
        }
    }

    private static func mergedOwnership(
        evidence: [ResidualOwnership],
        applicationCount: Int
    ) -> ResidualOwnership {
        if applicationCount > 1 { return .shared }
        if evidence.contains(.shared) { return .shared }
        if evidence.contains(.unknown) { return .unknown }
        if evidence.contains(.heuristic) { return .heuristic }
        return evidence.contains(.exclusive) ? .exclusive : .unknown
    }

    private static func stableEvidence(_ evidence: [ResidualEvidence]) -> [ResidualEvidence] {
        Array(Set(evidence)).sorted {
            $0.code == $1.code ? $0.detail < $1.detail : $0.code < $1.code
        }
    }

    private static func makeGroupDrafts(
        _ roots: [ApplicationAssociationRoot: [ResidualItem]]
    ) -> [PublishedGroupDraft] {
        var result: [PublishedGroupDraft] = []
        var indexByID: [String: Int] = [:]
        for root in ApplicationAssociationRoot.allCases {
            let items = roots[root] ?? []
            guard !items.isEmpty else { continue }
            let descriptor = groupDescriptor(root)
            if let index = indexByID[descriptor.id] {
                result[index].items = mergeSortedItems(result[index].items, items)
            } else {
                indexByID[descriptor.id] = result.count
                result.append(PublishedGroupDraft(
                    id: descriptor.id,
                    label: descriptor.label,
                    items: items
                ))
            }
        }
        return result
    }

    private static func makePublishedResiduals(
        roots: [ApplicationAssociationRoot: [ResidualItem]],
        physicalSummary: AppSizeSummary,
        fallbackSummary: AppSizeSummary
    ) -> PublishedResiduals {
        let drafts = makeGroupDrafts(roots)
        let groups = drafts.map { draft in
            let physical = physicalSummary.groups[draft.id] ?? GroupSizeSummary()
            let fallback = fallbackSummary.groups[draft.id] ?? GroupSizeSummary()
            return ResidualGroup(
                id: draft.id,
                label: draft.label,
                items: draft.items,
                totalSize: physical.totalSize + fallback.totalSize,
                reclaimableSize: physical.reclaimableSize + fallback.reclaimableSize
            )
        }
        let itemCount = roots.values.reduce(0) { $0 + $1.count }
        return PublishedResiduals(
            residuals: AppResidualFiles(
                groups: groups,
                totalSize: physicalSummary.totalSize + fallbackSummary.totalSize,
                reclaimableSize: physicalSummary.reclaimableSize
                    + fallbackSummary.reclaimableSize,
                totalItemCount: itemCount
            ),
            itemAggregationCount: itemCount
        )
    }

    private static func fallbackSizeSummary(
        _ records: [FallbackPublicationItem]
    ) -> AppSizeSummary {
        struct SelectionRank: Comparable {
            let depth: Int
            let path: String
            let groupOrder: Int

            static func < (lhs: SelectionRank, rhs: SelectionRank) -> Bool {
                if lhs.depth != rhs.depth { return lhs.depth < rhs.depth }
                if lhs.path != rhs.path { return lhs.path < rhs.path }
                return lhs.groupOrder < rhs.groupOrder
            }
        }

        struct RankedRecord {
            let record: FallbackPublicationItem
            let rank: SelectionRank
        }

        // `matched` is path-sorted before grouping, so each application's records
        // arrive in lexical order. Descendants of a selected parent are contiguous.
        var currentSelectedRoot: String?
        var withoutIdentity: [FallbackPublicationItem] = []
        var byIdentity: [ObjectKey: RankedRecord] = [:]
        for record in records {
            if let currentSelectedRoot,
               TraversalRootPlanner.contains(currentSelectedRoot, path: record.item.path) {
                continue
            }
            currentSelectedRoot = nil

            if let identity = record.item.fileIdentity {
                let objectKey = ObjectKey(device: identity.device, inode: identity.inode)
                let ranked = RankedRecord(
                    record: record,
                    rank: SelectionRank(
                        depth: (record.item.path as NSString).pathComponents.count,
                        path: record.item.path,
                        groupOrder: rootOrder(record.root)
                    )
                )
                if let existing = byIdentity[objectKey] {
                    if ranked.rank < existing.rank { byIdentity[objectKey] = ranked }
                    continue
                }
                byIdentity[objectKey] = ranked
            } else {
                withoutIdentity.append(record)
            }
            currentSelectedRoot = record.item.path
        }

        var summary = AppSizeSummary()
        for record in withoutIdentity + byIdentity.values.map(\.record) {
            let descriptor = groupDescriptor(record.root)
            summary.totalSize += record.item.size
            summary.groups[descriptor.id, default: GroupSizeSummary()].totalSize
                += record.item.size
            if record.item.canBulkSelect {
                summary.reclaimableSize += record.item.size
                summary.groups[descriptor.id, default: GroupSizeSummary()].reclaimableSize
                    += record.item.size
            }
        }
        return summary
    }

    private static func mergeSortedItems(
        _ lhs: [ResidualItem],
        _ rhs: [ResidualItem]
    ) -> [ResidualItem] {
        var result: [ResidualItem] = []
        result.reserveCapacity(lhs.count + rhs.count)
        var left = 0
        var right = 0
        while left < lhs.count, right < rhs.count {
            if lhs[left].path <= rhs[right].path {
                result.append(lhs[left])
                left += 1
            } else {
                result.append(rhs[right])
                right += 1
            }
        }
        result.append(contentsOf: lhs[left...])
        result.append(contentsOf: rhs[right...])
        return result
    }

    private static func physicalSizeSummaries(
        objects: [ResidualPhysicalObjectFact],
        membershipsByCandidatePath: [String: Set<PhysicalMembership>]
    ) -> [ApplicationCatalogKey: AppSizeSummary] {
        struct ObjectCoverage {
            var allocatedBytes: Int64 = 0
            var linkCount: UInt64 = 1
            var groupsByApplication: [ApplicationCatalogKey: Set<PublishedGroupKey>] = [:]
            var selectablePathsByApplication: [ApplicationCatalogKey: Set<String>] = [:]
            var selectableGroupsByApplication: [ApplicationCatalogKey: Set<PublishedGroupKey>] = [:]
        }

        var coverageByObject: [ObjectKey: ObjectCoverage] = [:]
        var resolver = ResidualAncestorLookup(valuesByPath: membershipsByCandidatePath)
        for object in objects {
            let memberships = resolver.values(coveringObjectAt: object.path)
            guard !memberships.isEmpty else { continue }

            let key = ObjectKey(device: object.device, inode: object.inode)
            var coverage = coverageByObject[key] ?? ObjectCoverage()
            coverage.allocatedBytes = max(coverage.allocatedBytes, object.allocatedBytes)
            coverage.linkCount = max(coverage.linkCount, max(1, object.linkCount))
            for membership in memberships {
                coverage.groupsByApplication[membership.applicationKey, default: []]
                    .insert(membership.group)
                if membership.selectable {
                    coverage.selectablePathsByApplication[membership.applicationKey, default: []]
                        .insert(object.path)
                    coverage.selectableGroupsByApplication[membership.applicationKey, default: []]
                        .insert(membership.group)
                }
            }
            coverageByObject[key] = coverage
        }

        var result: [ApplicationCatalogKey: AppSizeSummary] = [:]
        for coverage in coverageByObject.values {
            for (applicationKey, groups) in coverage.groupsByApplication {
                guard let totalGroup = groups.min(by: groupComesBefore) else { continue }
                var summary = result[applicationKey] ?? AppSizeSummary()
                summary.totalSize += coverage.allocatedBytes
                summary.groups[totalGroup.id, default: GroupSizeSummary()].totalSize
                    += coverage.allocatedBytes

                let selectedPaths = coverage.selectablePathsByApplication[applicationKey] ?? []
                if UInt64(selectedPaths.count) >= coverage.linkCount,
                   let reclaimableGroup = coverage
                    .selectableGroupsByApplication[applicationKey]?
                    .min(by: groupComesBefore) {
                    summary.reclaimableSize += coverage.allocatedBytes
                    summary.groups[reclaimableGroup.id, default: GroupSizeSummary()]
                        .reclaimableSize += coverage.allocatedBytes
                }
                result[applicationKey] = summary
            }
        }
        return result
    }

    private static func groupComesBefore(
        _ lhs: PublishedGroupKey,
        _ rhs: PublishedGroupKey
    ) -> Bool {
        lhs.order == rhs.order ? lhs.id < rhs.id : lhs.order < rhs.order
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
        let information = value.unicodeScalars.filter(CharacterSet.alphanumerics.contains)
        if information.count >= 3 { return true }
        return information.count >= 2 && information.contains { !$0.isASCII }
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
            guard snapshot.catalogGeneration == generation else {
                if building?.id == buildID {
                    building = nil
                    cached = nil
                }
                throw CancellationError()
            }
            // Association roots such as ~/Library/Preferences change constantly. A root that
            // moved during the build makes the snapshot unfit for caching, not unfit for
            // display: hand it to this caller and rebuild on the next request. Deletion
            // re-validates every target on its own.
            guard builder.signaturesMatch(snapshot) else {
                if building?.id == buildID {
                    building = nil
                    cached = nil
                }
                return snapshot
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
