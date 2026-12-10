import Foundation

/// 清理确认面板的展示模型。大小与结果页使用同一个物理空间口径。
public struct CleanupConfirmation: Sendable {
    public struct Section: Sendable {
        public let disposition: CleanupDisposition
        public let items: [CleanableItem]
        public let totalBytes: Int64
        public let restrictedIDs: Set<UUID>

        public var count: Int { items.count }

        public func isRestricted(_ item: CleanableItem) -> Bool {
            restrictedIDs.contains(item.id)
        }
    }

    public let permanent: Section
    public let trash: Section
    /// 存在永久删除的受限条目时，必须额外确认后才能开始。
    public let requiresAcknowledgement: Bool

    public init(items: [CleanableItem], allKnownItems: [CleanableItem]) {
        permanent = Self.section(.permanent, from: items, allKnownItems: allKnownItems)
        trash = Self.section(.trash, from: items, allKnownItems: allKnownItems)
        requiresAcknowledgement = !permanent.restrictedIDs.isEmpty
    }

    public func canConfirm(acknowledged: Bool) -> Bool {
        !requiresAcknowledgement || acknowledged
    }

    private static func section(
        _ disposition: CleanupDisposition,
        from items: [CleanableItem],
        allKnownItems: [CleanableItem]
    ) -> Section {
        let grouped = items.filter { CleanupDispositionCatalog.disposition(of: $0) == disposition }
        let restricted = Set(grouped.filter { !CleanupSelectionPolicy.isBulkEligible($0) }.map(\.id))
        let bytes = PhysicalSizeCalculator.estimatedReclaimableBytes(
            selected: grouped,
            allKnownItems: allKnownItems
        )
        return Section(
            disposition: disposition,
            items: grouped,
            totalBytes: bytes,
            restrictedIDs: restricted
        )
    }
}
