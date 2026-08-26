import Foundation

private let applicationCatalogCanonicalPath: @Sendable (URL) -> String = { url in
    url.resolvingSymlinksInPath().standardizedFileURL.path
}

public actor ApplicationCatalogStore {
    /// Callback 只能同步入队，不能跨任意 suspension point 重入 store actor。
    public typealias DiscoveryHandler = @Sendable (InstalledApp) -> Void

    private actor EventRelay {
        private weak var store: ApplicationCatalogStore?

        init(store: ApplicationCatalogStore) {
            self.store = store
        }

        func publish(_ application: InstalledApp, buildID: UUID) async {
            guard let store else { return }
            await store.publish(application, buildID: buildID)
        }
    }

    private struct RootSignature: Hashable, Sendable {
        let path: String
        let exists: Bool
        let modificationNanoseconds: Int64
        let fileNumber: UInt64
    }

    private struct CachedCatalog {
        let signatures: [RootSignature]
        let catalog: InstalledApplicationCatalog
    }

    private struct BuildingCatalog {
        let id: UUID
        let signatures: [RootSignature]
        let task: Task<InstalledApplicationCatalog, Error>
        var listeners: [UUID: DiscoveryHandler]
        var published: [InstalledApp]
    }

    private struct BuildingMetadataCatalog {
        let id: UUID
        let signatures: [RootSignature]
        let task: Task<InstalledApplicationCatalog, Error>
    }

    private struct ApplicationDraft: Sendable {
        let catalogKey: ApplicationCatalogKey
        let name: String
        let executableName: String?
        let bundleID: String
        let version: String
        let path: String
        let iconPath: String?
        let vendorToken: String?
        let productToken: String?
        let fileIdentity: FileIdentity?

        func application(size: Int64) -> InstalledApp {
            InstalledApp(
                catalogKey: catalogKey,
                name: name,
                executableName: executableName,
                bundleID: bundleID,
                version: version,
                path: path,
                bundleSize: size,
                iconPath: iconPath,
                vendorToken: vendorToken,
                productToken: productToken,
                fileIdentity: fileIdentity
            )
        }
    }

    private struct ParseOutcome: Sendable {
        let draft: ApplicationDraft?
        let diagnostics: [ApplicationCatalogDiagnostic]
    }

    private struct CalibrationOutcome: Sendable {
        let application: InstalledApp
        let diagnostic: ApplicationCatalogDiagnostic?
    }

    private struct ApplicationCandidate: Sendable {
        let sourcePath: String
        let canonicalRoot: String
    }

    private let roots: [String]
    private let sizeProvider: any ApplicationBundleSizeProviding
    private let traversalBuilder: any TraversalSnapshotBuilding
    private let identityProvider: any FileIdentityProviding
    private let pathCanonicalizer: @Sendable (URL) -> String
    private var cached: CachedCatalog?
    private var building: BuildingCatalog?
    private var metadataCached: CachedCatalog?
    private var metadataBuilding: BuildingMetadataCatalog?

    public static func defaultRoots(homeDirectory: String = DiskScanner.homeDirectory) -> [String] {
        [
            "/Applications",
            (homeDirectory as NSString).appendingPathComponent("Applications"),
        ]
    }

    public init(
        homeDirectory: String = DiskScanner.homeDirectory,
        sizeProvider: any ApplicationBundleSizeProviding = SpotlightApplicationBundleSizeProvider(),
        identityProvider: any FileIdentityProviding = POSIXFileIdentityProvider()
    ) {
        self.roots = Self.defaultRoots(homeDirectory: homeDirectory)
        self.sizeProvider = sizeProvider
        self.traversalBuilder = TraversalSnapshotBuilder()
        self.identityProvider = identityProvider
        self.pathCanonicalizer = applicationCatalogCanonicalPath
    }

    public init(
        roots: [String],
        sizeProvider: any ApplicationBundleSizeProviding = SpotlightApplicationBundleSizeProvider(),
        identityProvider: any FileIdentityProviding = POSIXFileIdentityProvider()
    ) {
        self.roots = Self.normalizedRoots(roots)
        self.sizeProvider = sizeProvider
        self.traversalBuilder = TraversalSnapshotBuilder()
        self.identityProvider = identityProvider
        self.pathCanonicalizer = applicationCatalogCanonicalPath
    }

    init(
        roots: [String],
        sizeProvider: any ApplicationBundleSizeProviding,
        traversalBuilder: any TraversalSnapshotBuilding,
        identityProvider: any FileIdentityProviding,
        pathCanonicalizer: @escaping @Sendable (URL) -> String = applicationCatalogCanonicalPath
    ) {
        self.roots = Self.normalizedRoots(roots)
        self.sizeProvider = sizeProvider
        self.traversalBuilder = traversalBuilder
        self.identityProvider = identityProvider
        self.pathCanonicalizer = pathCanonicalizer
    }

    deinit {
        building?.task.cancel()
        metadataBuilding?.task.cancel()
    }

    public func catalog(
        onDiscovered: DiscoveryHandler? = nil
    ) async throws -> InstalledApplicationCatalog {
        let signatures = Self.rootSignatures(roots, canonicalize: pathCanonicalizer)
        if let cached, cached.signatures == signatures {
            if let onDiscovered {
                for app in cached.catalog.applications {
                    onDiscovered(app)
                }
            }
            return cached.catalog
        }

        let listenerID = UUID()
        let task: Task<InstalledApplicationCatalog, Error>
        let buildID: UUID
        if var building, building.signatures == signatures {
            if let onDiscovered {
                building.listeners[listenerID] = onDiscovered
                let replay = building.published
                self.building = building
                for app in replay {
                    onDiscovered(app)
                }
            } else {
                self.building = building
            }
            task = building.task
            buildID = building.id
        } else {
            building?.task.cancel()
            let id = UUID()
            let generation = UUID()
            let roots = self.roots
            let sizeProvider = self.sizeProvider
            let traversalBuilder = self.traversalBuilder
            let identityProvider = self.identityProvider
            let pathCanonicalizer = self.pathCanonicalizer
            let eventRelay = EventRelay(store: self)
            let task = Task.detached {
                try await Self.buildCatalog(
                    generation: generation,
                    roots: roots,
                    sizeProvider: sizeProvider,
                    traversalBuilder: traversalBuilder,
                    identityProvider: identityProvider,
                    canonicalize: pathCanonicalizer
                ) { app in
                    await eventRelay.publish(app, buildID: id)
                }
            }
            self.building = BuildingCatalog(
                id: id,
                signatures: signatures,
                task: task,
                listeners: onDiscovered.map { [listenerID: $0] } ?? [:],
                published: []
            )
            self.cached = nil
            buildID = id
            return try await finish(
                task: task,
                buildID: buildID,
                listenerID: listenerID,
                signatures: signatures
            )
        }

        return try await finish(
            task: task,
            buildID: buildID,
            listenerID: listenerID,
            signatures: signatures
        )
    }

    /// 只解析应用包元数据与文件身份，不查询 Spotlight 大小，也不启动 bundle 遍历。
    /// 该结果仅缓存在当前 store 会话内；如果相同根签名的完整 catalog 已可用，
    /// 直接复用完整结果。metadata 与完整 build 独立共享、取消和提交，互不覆盖。
    public func metadataCatalog() async throws -> InstalledApplicationCatalog {
        let signatures = Self.rootSignatures(roots, canonicalize: pathCanonicalizer)
        if let cached, cached.signatures == signatures {
            return cached.catalog
        }
        if let metadataCached, metadataCached.signatures == signatures {
            return metadataCached.catalog
        }

        let task: Task<InstalledApplicationCatalog, Error>
        let buildID: UUID
        if let metadataBuilding, metadataBuilding.signatures == signatures {
            task = metadataBuilding.task
            buildID = metadataBuilding.id
        } else {
            metadataBuilding?.task.cancel()
            let id = UUID()
            let generation = UUID()
            let roots = self.roots
            let identityProvider = self.identityProvider
            let pathCanonicalizer = self.pathCanonicalizer
            let newTask = Task.detached {
                try Self.buildMetadataCatalog(
                    generation: generation,
                    roots: roots,
                    identityProvider: identityProvider,
                    canonicalize: pathCanonicalizer
                )
            }
            metadataBuilding = BuildingMetadataCatalog(
                id: id,
                signatures: signatures,
                task: newTask
            )
            metadataCached = nil
            task = newTask
            buildID = id
        }

        return try await finishMetadata(
            task: task,
            buildID: buildID,
            signatures: signatures
        )
    }

    public func refresh() {
        building?.task.cancel()
        metadataBuilding?.task.cancel()
        building = nil
        metadataBuilding = nil
        cached = nil
        metadataCached = nil
    }

    private func finish(
        task: Task<InstalledApplicationCatalog, Error>,
        buildID: UUID,
        listenerID: UUID,
        signatures: [RootSignature]
    ) async throws -> InstalledApplicationCatalog {
        defer { removeListener(listenerID, buildID: buildID) }
        do {
            let catalog = try await Self.waitForSharedBuild(task)
            try Task.checkCancellation()
            let isCurrentBuild = building?.id == buildID
            let isCommittedBuild = cached?.signatures == signatures
                && cached?.catalog.generation == catalog.generation
            guard isCurrentBuild || isCommittedBuild else {
                throw CancellationError()
            }
            if building?.id == buildID {
                cached = CachedCatalog(signatures: signatures, catalog: catalog)
                building = nil
            }
            return catalog
        } catch {
            if !Task.isCancelled, building?.id == buildID {
                building = nil
            }
            throw error
        }
    }

    private func removeListener(_ listenerID: UUID, buildID: UUID) {
        guard var building, building.id == buildID else { return }
        building.listeners.removeValue(forKey: listenerID)
        self.building = building
    }

    private func finishMetadata(
        task: Task<InstalledApplicationCatalog, Error>,
        buildID: UUID,
        signatures: [RootSignature]
    ) async throws -> InstalledApplicationCatalog {
        do {
            let catalog = try await Self.waitForSharedBuild(task)
            try Task.checkCancellation()
            let isCurrentBuild = metadataBuilding?.id == buildID
            let isCommittedBuild = metadataCached?.signatures == signatures
                && metadataCached?.catalog.generation == catalog.generation
            guard isCurrentBuild || isCommittedBuild else {
                throw CancellationError()
            }
            if isCurrentBuild {
                metadataCached = CachedCatalog(signatures: signatures, catalog: catalog)
                metadataBuilding = nil
            }
            return catalog
        } catch {
            if !Task.isCancelled, metadataBuilding?.id == buildID {
                metadataBuilding = nil
            }
            throw error
        }
    }

    private nonisolated static func waitForSharedBuild(
        _ task: Task<InstalledApplicationCatalog, Error>
    ) async throws -> InstalledApplicationCatalog {
        let waiter = CatalogBuildWaiter<InstalledApplicationCatalog>()
        return try await withTaskCancellationHandler {
            try await waiter.value(of: task)
        } onCancel: {
            waiter.cancel()
        }
    }

    private func publish(_ application: InstalledApp, buildID: UUID) {
        guard var building, building.id == buildID else { return }
        building.published.append(application)
        let listeners = Array(building.listeners.values)
        self.building = building
        for listener in listeners {
            listener(application)
        }
    }

    private nonisolated static func buildCatalog(
        generation: UUID,
        roots: [String],
        sizeProvider: any ApplicationBundleSizeProviding,
        traversalBuilder: any TraversalSnapshotBuilding,
        identityProvider: any FileIdentityProviding,
        canonicalize: @escaping @Sendable (URL) -> String,
        publish: @escaping @Sendable (InstalledApp) async -> Void
    ) async throws -> InstalledApplicationCatalog {
        try Task.checkCancellation()
        let discovery = discoverApplicationPaths(roots: roots, canonicalize: canonicalize)
        var applications: [InstalledApp] = []
        var missing: [ApplicationDraft] = []
        var diagnostics = discovery.diagnostics

        for path in discovery.paths {
            try Task.checkCancellation()
            let outcome = parseApplication(at: path, identityProvider: identityProvider)
            diagnostics.append(contentsOf: outcome.diagnostics)
            guard let draft = outcome.draft else { continue }
            let spotlightSize = sizeProvider.physicalSize(at: URL(fileURLWithPath: draft.path))
            try Task.checkCancellation()
            if let size = spotlightSize, size > 0 {
                let app = draft.application(size: size)
                applications.append(app)
                try Task.checkCancellation()
                await publish(app)
                try Task.checkCancellation()
            } else {
                missing.append(draft)
            }
        }

        if !missing.isEmpty {
            let missingRoots = TraversalRootPlanner.minimalRoots(missing.map(\.path))
            let traversalStore = TraversalSnapshotStore(
                roots: missingRoots,
                builder: traversalBuilder
            )
            try await withThrowingTaskGroup(of: CalibrationOutcome.self) { group in
                for draft in missing {
                    group.addTask {
                        do {
                            let measurement = try await traversalStore.measurement(at: draft.path)
                            let size = measurement?.allocatedBytes ?? 0
                            return CalibrationOutcome(
                                application: draft.application(size: size),
                                diagnostic: measurement == nil || measurement?.completed == false
                                    ? ApplicationCatalogDiagnostic(
                                        path: draft.path,
                                        reason: .sizeUnavailable,
                                        detail: "Traversal did not produce a complete bundle measurement"
                                    )
                                    : nil
                            )
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            return CalibrationOutcome(
                                application: draft.application(size: 0),
                                diagnostic: ApplicationCatalogDiagnostic(
                                    path: draft.path,
                                    reason: .sizeUnavailable,
                                    detail: String(describing: error)
                                )
                            )
                        }
                    }
                }
                for try await outcome in group {
                    applications.append(outcome.application)
                    if let diagnostic = outcome.diagnostic {
                        diagnostics.append(diagnostic)
                    }
                    try Task.checkCancellation()
                    await publish(outcome.application)
                    try Task.checkCancellation()
                }
            }
        }

        applications.sort {
            let comparison = $0.name.localizedCaseInsensitiveCompare($1.name)
            return comparison == .orderedSame
                ? $0.catalogKey.canonicalPath < $1.catalogKey.canonicalPath
                : comparison == .orderedAscending
        }
        diagnostics.sort {
            $0.path == $1.path ? $0.reason.rawValue < $1.reason.rawValue : $0.path < $1.path
        }
        try Task.checkCancellation()
        return InstalledApplicationCatalog(
            generation: generation,
            applications: applications,
            diagnostics: diagnostics
        )
    }

    private nonisolated static func buildMetadataCatalog(
        generation: UUID,
        roots: [String],
        identityProvider: any FileIdentityProviding,
        canonicalize: @escaping @Sendable (URL) -> String
    ) throws -> InstalledApplicationCatalog {
        try Task.checkCancellation()
        let discovery = discoverApplicationPaths(roots: roots, canonicalize: canonicalize)
        var applications: [InstalledApp] = []
        applications.reserveCapacity(discovery.paths.count)
        var diagnostics = discovery.diagnostics

        for path in discovery.paths {
            try Task.checkCancellation()
            let outcome = parseApplication(at: path, identityProvider: identityProvider)
            try Task.checkCancellation()
            diagnostics.append(contentsOf: outcome.diagnostics)
            if let draft = outcome.draft {
                applications.append(draft.application(size: 0))
            }
        }

        applications.sort {
            let comparison = $0.name.localizedCaseInsensitiveCompare($1.name)
            return comparison == .orderedSame
                ? $0.catalogKey.canonicalPath < $1.catalogKey.canonicalPath
                : comparison == .orderedAscending
        }
        diagnostics.sort {
            $0.path == $1.path ? $0.reason.rawValue < $1.reason.rawValue : $0.path < $1.path
        }
        try Task.checkCancellation()
        return InstalledApplicationCatalog(
            generation: generation,
            applications: applications,
            diagnostics: diagnostics
        )
    }

    private nonisolated static func discoverApplicationPaths(
        roots: [String],
        canonicalize: @Sendable (URL) -> String
    ) -> (paths: [String], diagnostics: [ApplicationCatalogDiagnostic]) {
        let fileManager = FileManager.default
        var candidates: [ApplicationCandidate] = []
        var diagnostics: [ApplicationCatalogDiagnostic] = []

        for root in roots.sorted() {
            if root == "/System/Applications" { continue }
            let rootURL = URL(fileURLWithPath: root, isDirectory: true)
            let canonicalRoot = canonicalize(rootURL)
            let directItems: [URL]
            do {
                directItems = try directoryContents(at: rootURL, fileManager: fileManager)
            } catch CocoaError.fileReadNoSuchFile {
                continue
            } catch {
                diagnostics.append(ApplicationCatalogDiagnostic(
                    path: root,
                    reason: .unreadableRoot,
                    detail: String(describing: error)
                ))
                continue
            }

            for item in directItems {
                if isApplication(item) {
                    candidates.append(ApplicationCandidate(
                        sourcePath: item.path,
                        canonicalRoot: canonicalRoot
                    ))
                    continue
                }
                guard isDirectory(item),
                      TraversalRootPlanner.contains(canonicalRoot, path: canonicalize(item))
                else { continue }
                guard let nestedItems = try? directoryContents(at: item, fileManager: fileManager) else {
                    continue
                }
                candidates.append(contentsOf: nestedItems.filter(isApplication).map {
                    ApplicationCandidate(
                        sourcePath: $0.path,
                        canonicalRoot: canonicalRoot
                    )
                })
            }
        }

        var seenCanonicalPaths: Set<String> = []
        var paths: [String] = []
        for candidate in candidates.sorted(by: { $0.sourcePath < $1.sourcePath }) {
            let path = canonicalize(URL(fileURLWithPath: candidate.sourcePath, isDirectory: true))
            guard TraversalRootPlanner.contains(candidate.canonicalRoot, path: path) else {
                diagnostics.append(ApplicationCatalogDiagnostic(
                    path: candidate.sourcePath,
                    reason: .outsideConfiguredRoot,
                    detail: "Canonical path escaped configured root: \(path)"
                ))
                continue
            }
            guard seenCanonicalPaths.insert(path).inserted else { continue }
            paths.append(path)
        }
        return (paths, diagnostics)
    }

    private nonisolated static func parseApplication(
        at path: String,
        identityProvider: any FileIdentityProviding
    ) -> ParseOutcome {
        let infoURL = URL(fileURLWithPath: path, isDirectory: true)
            .appendingPathComponent("Contents/Info.plist")
        let data: Data
        do {
            data = try Data(contentsOf: infoURL)
        } catch {
            return ParseOutcome(
                draft: nil,
                diagnostics: [ApplicationCatalogDiagnostic(
                    path: path,
                    reason: .unreadableInfoPlist,
                    detail: String(describing: error)
                )]
            )
        }

        let plist: [String: Any]
        do {
            guard let dictionary = try PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
            ) as? [String: Any] else {
                throw CocoaError(.propertyListReadCorrupt)
            }
            plist = dictionary
        } catch {
            return ParseOutcome(
                draft: nil,
                diagnostics: [ApplicationCatalogDiagnostic(
                    path: path,
                    reason: .invalidInfoPlist,
                    detail: String(describing: error)
                )]
            )
        }

        guard let bundleID = (plist["CFBundleIdentifier"] as? String)?.trimmingCharacters(
            in: .whitespacesAndNewlines
        ), !bundleID.isEmpty else {
            return ParseOutcome(
                draft: nil,
                diagnostics: [ApplicationCatalogDiagnostic(
                    path: path,
                    reason: .missingBundleIdentifier
                )]
            )
        }

        let localized = localizedInfoDictionary(at: path)
        let name = resolvedName(plist: plist, localized: localized, path: path)
        let executable = nonEmptyString(plist["CFBundleExecutable"])
        let version = nonEmptyString(plist["CFBundleShortVersionString"]) ?? ""
        let iconPath = nonEmptyString(plist["CFBundleIconFile"]).map {
            (path as NSString).appendingPathComponent("Contents/Resources/\($0)")
        }
        let tokens = InstalledApp.vendorProductTokens(bundleIdentifier: bundleID)
        let identity = try? identityProvider.identity(at: path)
        var diagnostics: [ApplicationCatalogDiagnostic] = []
        if identity == nil {
            diagnostics.append(ApplicationCatalogDiagnostic(
                path: path,
                reason: .missingFileIdentity
            ))
        }
        return ParseOutcome(
            draft: ApplicationDraft(
                catalogKey: ApplicationCatalogKey(
                    bundleIdentifier: bundleID,
                    canonicalPath: path
                ),
                name: name,
                executableName: executable,
                bundleID: bundleID,
                version: version,
                path: path,
                iconPath: iconPath,
                vendorToken: tokens.vendor,
                productToken: tokens.product,
                fileIdentity: identity
            ),
            diagnostics: diagnostics
        )
    }

    private nonisolated static func localizedInfoDictionary(at appPath: String) -> [String: Any]? {
        let resources = URL(fileURLWithPath: appPath, isDirectory: true)
            .appendingPathComponent("Contents/Resources", isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: resources,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        let localizations = items
            .filter { $0.pathExtension == "lproj" && isDirectory($0) }
            .map { $0.deletingPathExtension().lastPathComponent }
        let preferred = Bundle.preferredLocalizations(from: localizations)
            + (localizations.contains("Base") ? ["Base"] : [])
        for localization in preferred {
            let stringsURL = resources
                .appendingPathComponent("\(localization).lproj", isDirectory: true)
                .appendingPathComponent("InfoPlist.strings")
            guard let data = try? Data(contentsOf: stringsURL),
                  let dictionary = try? PropertyListSerialization.propertyList(
                    from: data,
                    options: [],
                    format: nil
                  ) as? [String: Any]
            else { continue }
            return dictionary
        }
        return nil
    }

    private nonisolated static func resolvedName(
        plist: [String: Any],
        localized: [String: Any]?,
        path: String
    ) -> String {
        nonEmptyString(localized?["CFBundleDisplayName"])
            ?? nonEmptyString(plist["CFBundleDisplayName"])
            ?? nonEmptyString(localized?["CFBundleName"])
            ?? nonEmptyString(plist["CFBundleName"])
            ?? ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    private nonisolated static func nonEmptyString(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private nonisolated static func directoryContents(
        at url: URL,
        fileManager: FileManager
    ) throws -> [URL] {
        try fileManager.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ).sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private nonisolated static func isApplication(_ url: URL) -> Bool {
        url.pathExtension.caseInsensitiveCompare("app") == .orderedSame && isDirectory(url)
    }

    private nonisolated static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    private nonisolated static func normalizedRoots(_ roots: [String]) -> [String] {
        Array(Set(roots.map { TraversalRootPlanner.normalized($0) })).sorted()
    }

    private nonisolated static func rootSignatures(
        _ roots: [String],
        canonicalize: @Sendable (URL) -> String
    ) -> [RootSignature] {
        var signatures: [RootSignature] = []
        for root in roots where root != "/System/Applications" {
            let rootState = rootSignature(at: root)
            signatures.append(rootState)
            guard rootState.exists else { continue }

            let rootURL = URL(fileURLWithPath: root, isDirectory: true)
            let canonicalRoot = canonicalize(rootURL)
            guard let items = try? directoryContents(
                at: rootURL,
                fileManager: FileManager.default
            ) else { continue }
            for item in items where !isApplication(item) && isDirectory(item) {
                let categoryPath = canonicalize(item)
                guard TraversalRootPlanner.contains(canonicalRoot, path: categoryPath) else {
                    continue
                }
                signatures.append(rootSignature(at: categoryPath))
            }
        }
        return signatures
    }

    private nonisolated static func rootSignature(at path: String) -> RootSignature {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else {
            return RootSignature(
                path: path,
                exists: false,
                modificationNanoseconds: 0,
                fileNumber: 0
            )
        }
        let date = attributes[.modificationDate] as? Date
        let fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        return RootSignature(
            path: path,
            exists: true,
            modificationNanoseconds: Int64((date?.timeIntervalSince1970 ?? 0) * 1_000_000_000),
            fileNumber: fileNumber
        )
    }
}

private final class CatalogBuildWaiter<Value: Sendable>: @unchecked Sendable {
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
