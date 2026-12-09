import Foundation
import MacCleanerCore

/// 设置里的排除规则。规则文件损坏时只展示提示，重置后才恢复增删。
@MainActor
@Observable
final class ExclusionRulesViewModel {
    private let manager: ExclusionManager
    private(set) var rules: [ExclusionRule] = []
    private(set) var unavailableMessage: String?

    var isUnavailable: Bool { unavailableMessage != nil }

    init(manager: ExclusionManager) {
        self.manager = manager
    }

    func reload() async {
        rules = await manager.rules
        unavailableMessage = await manager.cleanupBlockedMessage()
    }

    func add(_ rule: ExclusionRule) async throws {
        try await manager.addRule(rule)
        await reload()
    }

    func setEnabled(_ enabled: Bool, id: UUID) async throws {
        guard let current = rules.first(where: { $0.id == id }), current.enabled != enabled else {
            return
        }
        try await manager.toggleRule(id: id)
        await reload()
    }

    func delete(id: UUID) async throws {
        try await manager.removeRule(id: id)
        await reload()
    }

    func resetToEmpty() async throws {
        try await manager.resetToEmptyRules()
        await reload()
    }

    func filtered(_ items: [CleanableItem], module: ModuleIdentifier) async -> [CleanableItem] {
        await manager.applyExclusions(to: items, module: module)
    }
}
