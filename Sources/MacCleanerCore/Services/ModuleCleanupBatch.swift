import Foundation

/// 一次多模块清理的进度通知。顺序固定为 `ModuleIdentifier.allCases`。
public enum ModuleCleanupNotice: Sendable {
    case willClean(index: Int, count: Int, displayName: String)
    case didClean(report: CleanupReport, errorMessage: String?)
}

/// 按固定模块顺序执行清理。单个模块抛错或找不到模块时，把该模块的条目记为失败并继续。
public enum ModuleCleanupBatch {
    public struct ModuleError: Sendable, Equatable {
        public let module: ModuleIdentifier
        public let message: String
    }

    public struct Outcome: Sendable {
        public let reports: [CleanupReport]
        public let moduleErrors: [ModuleError]
    }

    public struct Entry {
        public let identifier: ModuleIdentifier
        public let displayName: String
        public let items: [CleanableItem]
        private let module: (any CleanerModule)?

        init(
            identifier: ModuleIdentifier,
            displayName: String,
            items: [CleanableItem],
            module: (any CleanerModule)?
        ) {
            self.identifier = identifier
            self.displayName = displayName
            self.items = items
            self.module = module
        }

        public func execute(dryRun: Bool) async -> (report: CleanupReport, error: ModuleError?) {
            guard let module else {
                return Self.failure(identifier: identifier, items: items, message: missingModuleMessage, dryRun: dryRun)
            }
            do {
                return (try await module.clean(items: items, dryRun: dryRun), nil)
            } catch {
                return Self.failure(
                    identifier: identifier,
                    items: items,
                    message: error.localizedDescription,
                    dryRun: dryRun
                )
            }
        }

        private var missingModuleMessage: String {
            "找不到清理模块 \(displayName)"
        }

        private static func failure(
            identifier: ModuleIdentifier,
            items: [CleanableItem],
            message: String,
            dryRun: Bool
        ) -> (report: CleanupReport, error: ModuleError?) {
            let report = CleanupReport(
                module: identifier,
                failedItems: items.map { item in
                    FailedItem(
                        path: item.path,
                        error: message,
                        reason: .unknown,
                        expectedSize: item.size
                    )
                },
                dryRun: dryRun
            )
            return (report, ModuleError(module: identifier, message: message))
        }
    }

    /// 同一标识出现多次时保留第一个。没有条目的模块不进入批次。
    public static func entries(
        items: [CleanableItem],
        modules: [any CleanerModule]
    ) -> [Entry] {
        let grouped = Dictionary(grouping: items, by: \.category)
        var byID: [ModuleIdentifier: any CleanerModule] = [:]
        for module in modules where byID[module.identifier] == nil {
            byID[module.identifier] = module
        }
        return ModuleIdentifier.allCases.compactMap { identifier in
            guard let batch = grouped[identifier], !batch.isEmpty else { return nil }
            let module = byID[identifier]
            return Entry(
                identifier: identifier,
                displayName: module?.displayName ?? identifier.displayName,
                items: batch,
                module: module
            )
        }
    }

    public struct CleanupPreparation: Sendable {
        public let items: [CleanableItem]
        public let excluded: [CleanableItem]
    }

    /// 规则文件不可用时抛出，不删除任何条目。命中规则的条目从待清理列表剔除。
    public static func prepare(
        items: [CleanableItem],
        exclusions: any ExclusionManaging
    ) async throws -> CleanupPreparation {
        if let message = await exclusions.cleanupBlockedMessage() {
            throw ExclusionStoreError(message: message)
        }
        let excluded = await exclusions.excludedFromCleanup(items)
        let excludedIDs = Set(excluded.map(\.id))
        return CleanupPreparation(
            items: items.filter { !excludedIDs.contains($0.id) },
            excluded: excluded
        )
    }

    public static func excludedReports(for items: [CleanableItem], dryRun: Bool) -> [CleanupReport] {
        let grouped = Dictionary(grouping: items, by: \.category)
        return ModuleIdentifier.allCases.compactMap { identifier in
            guard let batch = grouped[identifier], !batch.isEmpty else { return nil }
            return CleanupReport(
                module: identifier,
                failedItems: batch.map {
                    FailedItem(
                        path: $0.path,
                        error: "命中排除规则",
                        reason: .unknown,
                        expectedSize: $0.size
                    )
                },
                dryRun: dryRun
            )
        }
    }

    public static func run(
        items: [CleanableItem],
        modules: [any CleanerModule],
        dryRun: Bool,
        exclusions: (any ExclusionManaging)? = nil,
        notify: (@Sendable (ModuleCleanupNotice) async -> Void)? = nil
    ) async throws -> Outcome {
        var pending = items
        var reports: [CleanupReport] = []
        if let exclusions {
            let prepared = try await prepare(items: items, exclusions: exclusions)
            pending = prepared.items
            reports.append(contentsOf: excludedReports(for: prepared.excluded, dryRun: dryRun))
        }
        let work = entries(items: pending, modules: modules)
        var errors: [ModuleError] = []
        for (index, entry) in work.enumerated() {
            await notify?(.willClean(index: index, count: work.count, displayName: entry.displayName))
            let result = await entry.execute(dryRun: dryRun)
            reports.append(result.report)
            if let error = result.error {
                errors.append(error)
            }
            await notify?(.didClean(report: result.report, errorMessage: result.error?.message))
        }
        return Outcome(reports: reports, moduleErrors: errors)
    }

    /// 汇总行与 CLI 完成摘要一致，并附上整模块失败的错误描述。
    public static func summaryLines(
        for outcome: Outcome,
        dryRun: Bool,
        formatSize: (Int64) -> String
    ) -> [String] {
        let facts = CleanupRunFacts(reports: outcome.reports, dryRun: dryRun)
        var lines = CleanupCLIPresentation.lines(for: facts, formatSize: formatSize)
        lines.append(contentsOf: outcome.moduleErrors.map { error in
            "\(error.module.displayName): \(error.message)"
        })
        return lines
    }

    /// 整模块抛错或任一条目失败都要让 `clean` 以非零退出。
    public static func hasFailures(_ outcome: Outcome) -> Bool {
        !outcome.moduleErrors.isEmpty || outcome.reports.contains { !$0.failedItems.isEmpty }
    }
}
