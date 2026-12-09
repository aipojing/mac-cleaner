import Foundation

/// 排除规则文件损坏或无法写回时，清理入口拒绝执行。
public struct ExclusionStoreError: LocalizedError, Sendable {
    public let message: String

    public var errorDescription: String? { message }
}

/// 排除管理统一协议。App、CLI 与定时扫描都通过 `ScanResultFilter`
/// 依赖本协议，保证所有入口使用同一套排除判断。
public protocol ExclusionManaging: Sendable {
    func applyExclusions(to items: [CleanableItem], module: ModuleIdentifier) async -> [CleanableItem]
    /// 规则文件不可用时返回给清理入口的提示；可用时为 nil。
    func cleanupBlockedMessage() async -> String?
    /// 按当前规则选出清理前必须留下的条目。
    func excludedFromCleanup(_ items: [CleanableItem]) async -> [CleanableItem]
}

extension ExclusionManaging {
    public func cleanupBlockedMessage() async -> String? { nil }

    public func excludedFromCleanup(_ items: [CleanableItem]) async -> [CleanableItem] { [] }
}

/// 管理排除规则的持久化和过滤逻辑
public actor ExclusionManager: ExclusionManaging {
    public static let shared = ExclusionManager()

    private var config: ExclusionConfig
    private let storePath: String
    private var unavailableMessage: String?

    public init(storePath: String? = nil) {
        self.storePath = storePath ?? Self.defaultStorePath()
        let loaded = Self.load(from: self.storePath)
        self.config = loaded.config
        self.unavailableMessage = loaded.blockedMessage
    }

    // MARK: - 规则管理

    public var rules: [ExclusionRule] {
        config.rules
    }

    public var enabledRules: [ExclusionRule] {
        config.rules.filter(\.enabled)
    }

    public func cleanupBlockedMessage() async -> String? {
        unavailableMessage
    }

    public func addRule(_ rule: ExclusionRule) throws {
        try ensureWritable()
        config.rules.append(rule)
        do {
            try persist()
        } catch {
            config.rules.removeLast()
            throw error
        }
    }

    public func removeRule(id: UUID) throws {
        try ensureWritable()
        let previous = config.rules
        config.rules.removeAll { $0.id == id }
        do {
            try persist()
        } catch {
            config.rules = previous
            throw error
        }
    }

    public func updateRule(_ rule: ExclusionRule) throws {
        try ensureWritable()
        guard let index = config.rules.firstIndex(where: { $0.id == rule.id }) else { return }
        let previous = config.rules[index]
        config.rules[index] = rule
        do {
            try persist()
        } catch {
            config.rules[index] = previous
            throw error
        }
    }

    /// 规则文件损坏时，写成空规则并恢复可写。已经挪走的备份文件保持不动。
    public func resetToEmptyRules() throws {
        let previousConfig = config
        let previousMessage = unavailableMessage
        config = .empty
        unavailableMessage = nil
        do {
            try persist()
        } catch {
            config = previousConfig
            unavailableMessage = previousMessage
            throw error
        }
    }

    public func toggleRule(id: UUID) throws {
        try ensureWritable()
        guard let index = config.rules.firstIndex(where: { $0.id == id }) else { return }
        let previous = config.rules[index]
        config.rules[index] = previous.withEnabled(!previous.enabled)
        do {
            try persist()
        } catch {
            config.rules[index] = previous
            throw error
        }
    }

    // MARK: - 过滤管道

    /// 对扫描结果应用所有启用的排除规则。模块范围看条目的 `sourceModules`。
    public func applyExclusions(to items: [CleanableItem], module _: ModuleIdentifier) async -> [CleanableItem] {
        partition(items).kept
    }

    public func excludedFromCleanup(_ items: [CleanableItem]) async -> [CleanableItem] {
        partition(items).excluded
    }

    /// 判断单个 item 是否应被排除
    private func shouldExclude(item: CleanableItem, rule: ExclusionRule, compiledRegex: NSRegularExpression?) -> Bool {
        switch rule.type {
        case .pathPattern:
            guard let pattern = rule.pattern else { return false }
            return matchesGlob(path: item.path, pattern: pattern, compiledRegex: compiledRegex)

        case .recency:
            guard let days = rule.days else { return false }
            return isRecentlyModified(path: item.path, withinDays: days)

        case .minSize:
            guard let minBytes = rule.minBytes else { return false }
            return item.size < minBytes

        case .permanentKeep:
            guard let keepPath = rule.pattern else { return false }
            return Self.protects(candidate: item.path, rulePath: keepPath)
        }
    }

    /// 候选是规则路径本身、它的子孙，或它的祖先时命中。
    static func protects(candidate: String, rulePath: String) -> Bool {
        guard !rulePath.isEmpty else { return false }
        return candidate == rulePath
            || candidate.hasPrefix(rulePath + "/")
            || rulePath.hasPrefix(candidate + "/")
    }

    private func partition(_ items: [CleanableItem]) -> (kept: [CleanableItem], excluded: [CleanableItem]) {
        let compiled = compiledRules(enabledRules)
        var kept: [CleanableItem] = []
        var excluded: [CleanableItem] = []
        for item in items {
            let hit = compiled.contains { rule, regex in
                ruleApplies(rule, to: item) && shouldExclude(item: item, rule: rule, compiledRegex: regex)
            }
            if hit {
                excluded.append(item)
            } else {
                kept.append(item)
            }
        }
        return (kept, excluded)
    }

    private func ruleApplies(_ rule: ExclusionRule, to item: CleanableItem) -> Bool {
        guard let modules = rule.modules else { return true }
        let sources = Set(item.sourceModules.map(\.rawValue))
        return modules.contains { sources.contains($0) }
    }

    private func compiledRules(_ rules: [ExclusionRule]) -> [(ExclusionRule, NSRegularExpression?)] {
        rules.map { rule in
            if rule.type == .pathPattern, let pattern = rule.pattern, pattern.contains("*") {
                return (rule, Self.compileGlob(pattern))
            }
            return (rule, nil)
        }
    }

    // MARK: - 匹配逻辑

    /// 将 glob 模式编译为 NSRegularExpression
    private static func compileGlob(_ pattern: String) -> NSRegularExpression? {
        var regex = "^"
        var i = pattern.startIndex
        while i < pattern.endIndex {
            let c = pattern[i]
            if c == "*" {
                let next = pattern.index(after: i)
                if next < pattern.endIndex && pattern[next] == "*" {
                    regex += ".*"
                    i = pattern.index(after: next)
                    continue
                } else {
                    regex += "[^/]*"
                }
            } else if c == "?" {
                regex += "[^/]"
            } else if ".+^${}()|[]\\".contains(c) {
                regex += "\\\(c)"
            } else {
                regex += String(c)
            }
            i = pattern.index(after: i)
        }
        regex += "$"
        return try? NSRegularExpression(pattern: regex)
    }

    /// 简单的 glob 模式匹配（支持 * 和 **），使用预编译的正则
    private func matchesGlob(path: String, pattern: String, compiledRegex: NSRegularExpression?) -> Bool {
        // 精确路径匹配，包含候选是被保护路径祖先的情况
        if !pattern.contains("*") {
            return Self.protects(candidate: path, rulePath: pattern)
        }

        guard let regex = compiledRegex else { return false }
        return regex.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil
    }

    /// 检查文件是否在最近 N 天内被修改
    private func isRecentlyModified(path: String, withinDays days: Int) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let modDate = attrs[.modificationDate] as? Date
        else { return false }

        let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? Date()
        return modDate > cutoff
    }

    // MARK: - 持久化

    private func ensureWritable() throws {
        if let unavailableMessage {
            throw ExclusionStoreError(message: unavailableMessage)
        }
    }

    private func persist() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data: Data
        do {
            data = try encoder.encode(config)
        } catch {
            throw ExclusionStoreError(message: "无法保存排除规则：\(error.localizedDescription)")
        }
        let directory = (storePath as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: storePath), options: .atomic)
        } catch {
            throw ExclusionStoreError(message: "无法保存排除规则：\(error.localizedDescription)")
        }
    }

    private struct LoadedStore {
        let config: ExclusionConfig
        let blockedMessage: String?
    }

    private static func load(from path: String) -> LoadedStore {
        guard let data = FileManager.default.contents(atPath: path) else {
            return LoadedStore(config: .empty, blockedMessage: nil)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let config = try? decoder.decode(ExclusionConfig.self, from: data) {
            return LoadedStore(config: config, blockedMessage: nil)
        }
        let backup = corruptBackupPath(for: path)
        let moved = (try? FileManager.default.moveItem(atPath: path, toPath: backup)) != nil
        let preserved = moved ? backup : path
        return LoadedStore(
            config: .empty,
            blockedMessage: "排除规则文件已损坏，已保留为 \(preserved)。修复前不能清理。"
        )
    }

    private static func corruptBackupPath(for path: String) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let stamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let candidate = "\(path).corrupt-\(stamp)"
        guard FileManager.default.fileExists(atPath: candidate) else { return candidate }
        return candidate + "-" + UUID().uuidString
    }

    private static func defaultStorePath() -> String {
        let home = DiskScanner.homeDirectory
        return "\(home)/Library/Application Support/MacCleaner/exclusions.json"
    }
}
