/// 一次清理运行的可验证事实，不把预览、废纸篓与实际释放混为同一数值。
public struct CleanupRunFacts: Sendable {
    public let dryRun: Bool
    public let expectedSize: Int64
    public let actualFreed: Int64
    public let trashedSize: Int64
    public let successCount: Int
    public let failureCount: Int
    public let failedItems: [FailedItem]
    /// 各模块报告的补充说明，按报告顺序合并。
    public let notes: [String]
    /// 有条目无法在删除时测量，实际释放沿用了扫描预估。
    public let freedIsEstimated: Bool

    public init(reports: [CleanupReport], dryRun: Bool) {
        self.dryRun = dryRun
        self.expectedSize = reports.reduce(0) { $0 + $1.expectedSize }
        self.actualFreed = reports.reduce(0) { $0 + $1.actualFreed }
        self.trashedSize = reports.reduce(0) { $0 + $1.trashedSize }
        self.successCount = reports.reduce(0) { $0 + $1.successCount }
        self.failureCount = reports.reduce(0) { $0 + $1.failureCount }
        self.failedItems = reports.flatMap(\.failedItems)
        self.notes = reports.flatMap(\.notes)
        self.freedIsEstimated = reports.contains(where: \.freedIsEstimated)
    }
}

/// 确认页与报告页共用的口径说明。
public enum CleanupAccountingCopy {
    public static let previewLabel = "预计可处理"
    public static let measuredFreedLabel = "实际释放"
    public static let estimatedFreedLabel = "实际释放（预估）"
    public static let reclaimEstimateLabel = "预计回收"
    public static let basisNote = "按已分配空间计算；仍有其他硬链接的文件不计入。无法在删除时测量的条目标注为预估。"

    public static func confirmationMessage(count: Int, sizeText: String) -> String {
        "将清理 \(count) 个项目，\(reclaimEstimateLabel) \(sizeText)。\(basisNote)"
    }

    public static func primaryLabel(dryRun: Bool, freedIsEstimated: Bool) -> String {
        if dryRun { return previewLabel }
        return freedIsEstimated ? estimatedFreedLabel : measuredFreedLabel
    }
}

/// CLI 的纯文本展示规则。格式化闭包由调用方注入，便于 CLI 保留 ANSI 颜色。
public enum CleanupCLIPresentation {
    public static func lines(
        for facts: CleanupRunFacts,
        formatSize: (Int64) -> String
    ) -> [String] {
        var lines: [String] = []
        if facts.dryRun {
            lines.append("\(CleanupAccountingCopy.previewLabel): \(formatSize(facts.expectedSize))")
        } else {
            if facts.actualFreed > 0 {
                let label = CleanupAccountingCopy.primaryLabel(
                    dryRun: false,
                    freedIsEstimated: facts.freedIsEstimated
                )
                lines.append("\(label): \(formatSize(facts.actualFreed))")
            }
            if facts.trashedSize > 0 {
                lines.append(
                    "已移入废纸篓: \(formatSize(facts.trashedSize))，清空废纸篓后才释放"
                )
            }
        }
        lines.append("成功: \(facts.successCount)  失败: \(facts.failureCount)")
        lines.append(contentsOf: facts.failedItems.compactMap { failure in
            failure.recoveryPath.map { "需要恢复: \($0)" }
        })
        lines.append(contentsOf: facts.notes)
        return lines
    }

    /// 每个失败条目一行：路径、原因分类和具体错误。
    public static func failureLines(for facts: CleanupRunFacts) -> [String] {
        facts.failedItems.map { item in
            "\(item.path): \(item.reason.localizedDescription) — \(item.error)"
        }
    }
}
