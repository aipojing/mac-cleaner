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

    public static func run(
        items: [CleanableItem],
        modules: [any CleanerModule],
        dryRun: Bool,
        notify: (@Sendable (ModuleCleanupNotice) async -> Void)? = nil
    ) async -> Outcome {
        let work = entries(items: items, modules: modules)
        var reports: [CleanupReport] = []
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
}
