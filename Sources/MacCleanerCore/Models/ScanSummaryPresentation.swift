import Foundation

/// 摘要页和结果分组共用的展示规则。
/// 没有候选的模块不进入卡片和分组；整个模块扫描失败时单独列出。
public struct ScanSummaryPresentation: Sendable {
    public struct FailedModule: Equatable, Sendable, Identifiable {
        public let module: ModuleIdentifier
        public let message: String
        public var id: ModuleIdentifier { module }
    }

    public static let emptyMessage = "没有发现可清理的内容"

    public let populatedResults: [ScanResult]
    public let failedModules: [FailedModule]

    public var isEmpty: Bool { populatedResults.isEmpty }
    public var showsDetails: Bool { !isEmpty }
    public var failedModuleCount: Int { failedModules.count }

    public init(results: [ScanResult]) {
        populatedResults = results.filter { !$0.items.isEmpty }
        failedModules = results.compactMap { result in
            guard let message = result.issues.first(where: { $0.reason == .moduleFailed })?.message else {
                return nil
            }
            return FailedModule(module: result.module, message: message)
        }
    }
}
