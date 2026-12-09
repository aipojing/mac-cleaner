import Foundation

/// 项目构建产物模块：按“产物目录 + 证据”识别项目内可重建目录
/// （Rust/Maven `target`、`node_modules`、`.venv` 等），命中后不再向内遍历。
///
/// 两个阶段：发现阶段对每个扫描根做一次 fts 遍历（`ProjectArtifactDiscovery`），
/// 测量阶段对每个命中目录调用 `context.directoryMeasurements(at:including:)`（Rust `target` 连同其 `incremental` 子目录一次遍历测完）。
/// Rust `target` 另外为达到阈值的 `incremental` 目录产出子条目。
///
/// 清理为永久删除（内容可重建，进废纸篓不释放空间）；删除前对每个条目
/// 重新执行规则匹配，允许根等于当前生效的扫描根列表。
public struct ProjectArtifactsModule: CleanerModule {
    public static let defaultMinimumArtifactSize: Int64 = 10 * 1024 * 1024
    public static let defaultMinimumIncrementalSize: Int64 = 1024 * 1024 * 1024

    public let identifier = ModuleIdentifier.projectArtifacts
    public let displayName = ModuleIdentifier.projectArtifacts.displayName
    public let description = ModuleIdentifier.projectArtifacts.description

    private let home: String
    private let rootOverrides: [String]?
    private let rootStore: ProjectRootStore
    public let minimumArtifactSize: Int64
    public let minimumIncrementalSize: Int64
    private let now: @Sendable () -> Date
    private let traversalExecutor: FileTraversalExecutor

    /// - Parameters:
    ///   - rootOverrides: 命令行 `--project-root`：覆盖本次运行的扫描根，不写配置。
    ///   - rootStore: 扫描根配置；默认位于主目录下的 Application Support。
    public init(
        homeDirectory: URL? = nil,
        rootOverrides: [String]? = nil,
        rootStore: ProjectRootStore? = nil,
        minimumArtifactSize: Int64 = defaultMinimumArtifactSize,
        minimumIncrementalSize: Int64 = defaultMinimumIncrementalSize,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(
            homeDirectory: homeDirectory,
            rootOverrides: rootOverrides,
            rootStore: rootStore,
            minimumArtifactSize: minimumArtifactSize,
            minimumIncrementalSize: minimumIncrementalSize,
            now: now,
            traversalExecutor: .shared
        )
    }

    package init(
        homeDirectory: URL? = nil,
        rootOverrides: [String]? = nil,
        rootStore: ProjectRootStore? = nil,
        minimumArtifactSize: Int64 = defaultMinimumArtifactSize,
        minimumIncrementalSize: Int64 = defaultMinimumIncrementalSize,
        now: @escaping @Sendable () -> Date = { Date() },
        traversalExecutor: FileTraversalExecutor
    ) {
        let home = homeDirectory?.path ?? DiskScanner.homeDirectory
        self.home = home
        self.rootOverrides = rootOverrides
        self.rootStore = rootStore ?? ProjectRootStore(home: home)
        self.minimumArtifactSize = minimumArtifactSize
        self.minimumIncrementalSize = minimumIncrementalSize
        self.now = now
        self.traversalExecutor = traversalExecutor
    }

    /// 本模块走已有的回退测量路径，不声明共享快照根。
    public var directorySizeRoots: [String] { [] }

    package var homePath: String { home }

    public func isAvailable() -> Bool { true }

    /// 当前生效的扫描根（含被丢弃的非法根记录）。
    public func effectiveRoots() -> ProjectRootResolution {
        rootStore.effectiveRoots(overrides: rootOverrides)
    }

    public func scan(context: ScanContext) async throws -> ScanResult {
        let start = Date()
        let resolution = effectiveRoots()
        let discovery = ProjectArtifactDiscovery(home: home, executor: traversalExecutor)

        var located: [(match: ProjectArtifactMatch, root: String)] = []
        for root in resolution.roots {
            if let shared = context.sharedWalks.walk(for: root) {
                located.append(contentsOf: shared.artifactMatches.map { (match: $0, root: root) })
                continue
            }
            let result = try await context.fileTaskLimiter.withPermit {
                try await discovery.discover(root: root)
            }
            located.append(contentsOf: result.matches.map { (match: $0, root: root) })
        }

        let items = try await measure(located, context: context)
        try Task.checkCancellation()
        return ScanResult(
            module: .projectArtifacts,
            items: await context.recordIdentities(of: items),
            scanDuration: Date().timeIntervalSince(start),
            issues: resolution.issues
        )
    }

    // MARK: - 测量阶段

    private func measure(
        _ located: [(match: ProjectArtifactMatch, root: String)],
        context: ScanContext
    ) async throws -> [CleanableItem] {
        let factory = ProjectArtifactItemFactory(now: now())
        let limiter = context.fileTaskLimiter
        return try await withThrowingTaskGroup(of: (Int, [CleanableItem]).self) { group in
            for (index, entry) in located.enumerated() {
                group.addTask {
                    let items = try await limiter.withPermit {
                        try await self.items(for: entry.match, root: entry.root, factory: factory, context: context)
                    }
                    return (index, items)
                }
            }
            var collected: [(Int, [CleanableItem])] = []
            for try await batch in group {
                collected.append(batch)
            }
            return collected.sorted { $0.0 < $1.0 }.flatMap(\.1)
        }
    }

    private func items(
        for match: ProjectArtifactMatch,
        root: String,
        factory: ProjectArtifactItemFactory,
        context: ScanContext
    ) async throws -> [CleanableItem] {
        // Rust target 与其 incremental 子目录在同一次遍历中测量，不再对子目录单独遍历一次
        let incrementalPaths = match.ecosystem == ProjectArtifactRules.cargoEcosystem
            ? ProjectArtifactItemFactory.incrementalDirectories(in: match.artifactPath)
            : []
        let measured = try await context.directoryMeasurements(
            at: match.artifactPath,
            including: incrementalPaths
        )
        let size = measured[match.artifactPath]?.allocatedBytes ?? 0
        guard size >= minimumArtifactSize else { return [] }
        let activity = ProjectArtifactItemFactory.activityDate(for: match, scanRoot: root)
        let parent = factory.parentItem(match: match, size: size, activity: activity)
        guard match.ecosystem == ProjectArtifactRules.cargoEcosystem else { return [parent] }

        var children: [CleanableItem] = []
        for path in incrementalPaths {
            let childSize = measured[path]?.allocatedBytes ?? 0
            guard childSize >= minimumIncrementalSize else { continue }
            children.append(factory.incrementalItem(
                match: match, incrementalPath: path, size: childSize, activity: activity
            ))
        }
        return [parent] + children
    }

    // MARK: - 清理

    public func clean(items: [CleanableItem], dryRun: Bool) async throws -> CleanupReport {
        // 被已选父条目覆盖的子条目先去掉：只删父目录一次
        let candidates = CandidateCoverage.removingCovered(items)
        var accepted: [CleanableItem] = []
        var rejected: [FailedItem] = []
        for item in candidates {
            if Self.rematches(item) {
                accepted.append(item)
            } else {
                rejected.append(FailedItem(
                    path: item.path,
                    error: "构建产物的识别证据已消失或路径不符合规则，已拒绝删除",
                    reason: .unsafeTarget,
                    expectedSize: item.size
                ))
            }
        }

        let catalog = DeletionPolicyCatalog(
            home: ProjectRootValidator.canonical(home),
            projectRoots: effectiveRoots().roots
        )
        let report = Deleter(policyCatalog: catalog).delete(
            items: accepted,
            module: .projectArtifacts,
            dryRun: dryRun,
            useTrash: false
        )
        return CleanupReport(
            module: .projectArtifacts,
            deletedItems: report.deletedItems,
            failedItems: rejected + report.failedItems,
            dryRun: dryRun
        )
    }

    /// 删除前重新匹配：普通条目要求规则仍然命中；`incremental` 子条目要求
    /// 路径形状符合两种位置之一，且所属 `target` 仍按 cargo 规则命中。
    static func rematches(_ item: CleanableItem) -> Bool {
        guard item.evidenceTags.contains(ProjectArtifactRules.incrementalTag) else {
            return ProjectArtifactRules.match(artifactPath: item.path) != nil
        }
        guard let target = ProjectArtifactRules.incrementalTargetPath(of: item.path) else { return false }
        return ProjectArtifactRules.match(artifactPath: target)?.ecosystem == ProjectArtifactRules.cargoEcosystem
    }
}
