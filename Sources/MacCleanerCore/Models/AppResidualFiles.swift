import Foundation

public struct ResidualGroup: Identifiable, Sendable {
    public let id: String  // location key
    public let label: String
    public let items: [ResidualItem]
    public let totalSize: Int64
    public let reclaimableSize: Int64

    public init(id: String, label: String, items: [ResidualItem]) {
        let summary = ResidualStoredSizeCalculator.summary(of: items)
        self.id = id
        self.label = label
        self.items = items
        self.totalSize = summary.totalSize
        self.reclaimableSize = summary.reclaimableSize
    }

    init(
        id: String,
        label: String,
        items: [ResidualItem],
        totalSize: Int64,
        reclaimableSize: Int64
    ) {
        self.id = id
        self.label = label
        self.items = items
        self.totalSize = totalSize
        self.reclaimableSize = reclaimableSize
    }
}

public struct ResidualEvidence: Sendable, Equatable, Hashable, Codable {
    public let code: String
    public let detail: String

    public init(code: String, detail: String) {
        self.code = code
        self.detail = detail
    }
}

public enum ResidualOwnershipPresentation: Sendable, Equatable {
    case exclusive
    case shared
    case heuristic
    case unknown

    public var label: String {
        switch self {
        case .exclusive: "专属关联"
        case .shared: "多个应用共享"
        case .heuristic: "名称推测"
        case .unknown: "归属未知"
        }
    }
}

public struct ResidualItem: Identifiable, Sendable {
    public let id: UUID
    public let path: String
    public let name: String
    public let size: Int64
    /// 扫描时记录的文件身份。nil 表示无法验证身份，卸载执行会被拒绝。
    public let fileIdentity: FileIdentity?
    public let ownership: ResidualOwnership
    public let associatedApplicationKeys: Set<ApplicationCatalogKey>
    public let evidence: [ResidualEvidence]

    public var canBulkSelect: Bool {
        ownership == .exclusive && fileIdentity != nil
    }

    /// 逐项勾选代表用户已明确确认，因此不限制归属置信度；文件身份仍是删除硬门槛。
    public var canSelectIndividually: Bool {
        fileIdentity != nil
    }

    public var ownershipPresentation: ResidualOwnershipPresentation {
        switch ownership {
        case .exclusive: .exclusive
        case .shared: .shared
        case .heuristic: .heuristic
        case .unknown: .unknown
        }
    }

    public var evidenceSummary: String? {
        let parts = evidence.compactMap { evidence -> String? in
            let code = evidence.code.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = evidence.detail.trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.isEmpty { return code.isEmpty ? nil : code }
            if code.isEmpty { return detail }
            return "\(detail)（\(code)）"
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// 兼容旧测试与调用方。新生产构造点应使用完整初始化器显式声明归属。
    public init(path: String, name: String, size: Int64, fileIdentity: FileIdentity? = nil) {
        self.init(
            path: path,
            name: name,
            size: size,
            fileIdentity: fileIdentity,
            ownership: .unknown,
            associatedApplicationKeys: [],
            evidence: []
        )
    }

    public init(
        path: String,
        name: String,
        size: Int64,
        fileIdentity: FileIdentity?,
        ownership: ResidualOwnership,
        associatedApplicationKeys: Set<ApplicationCatalogKey>,
        evidence: [ResidualEvidence]
    ) {
        self.id = UUID()
        self.path = path
        self.name = name
        self.size = size
        self.fileIdentity = fileIdentity
        self.ownership = ownership
        self.associatedApplicationKeys = associatedApplicationKeys
        self.evidence = evidence
    }

    /// 内部完整初始化器：复制时保留同一 id。
    private init(
        id: UUID,
        path: String,
        name: String,
        size: Int64,
        fileIdentity: FileIdentity?,
        ownership: ResidualOwnership,
        associatedApplicationKeys: Set<ApplicationCatalogKey>,
        evidence: [ResidualEvidence]
    ) {
        self.id = id
        self.path = path
        self.name = name
        self.size = size
        self.fileIdentity = fileIdentity
        self.ownership = ownership
        self.associatedApplicationKeys = associatedApplicationKeys
        self.evidence = evidence
    }

    /// 返回带指定身份的副本（同一 id）。
    public func withFileIdentity(_ identity: FileIdentity?) -> ResidualItem {
        ResidualItem(
            id: id,
            path: path,
            name: name,
            size: size,
            fileIdentity: identity,
            ownership: ownership,
            associatedApplicationKeys: associatedApplicationKeys,
            evidence: evidence
        )
    }
}

public struct AppResidualFiles: Sendable {
    public let groups: [ResidualGroup]
    public let totalSize: Int64

    /// 当前可批量选择项预计能释放的物理空间。父子重叠与硬链接均按
    /// device/inode 集合级去重；常规文件仍有未覆盖硬链接时不计入。
    public let reclaimableSize: Int64
    public let totalItemCount: Int

    public var isEmpty: Bool {
        groups.isEmpty
    }

    /// 已选残留的占用。父子包含和同一 inode 只计一次，与总计同一口径。
    public func storedSize(matching paths: Set<String>) -> Int64 {
        let matched = groups.flatMap(\.items).filter { paths.contains($0.path) }
        return ResidualStoredSizeCalculator.summary(of: matched).totalSize
    }

    /// 卸载时提交的残留。已被选中祖先覆盖的后代不提交，避免删父目录后记成“不存在”。
    public func uninstallItems(matching paths: Set<String>) -> [ResidualItem] {
        let matched = groups.flatMap(\.items).filter {
            paths.contains($0.path) && $0.canSelectIndividually
        }
        return ResidualStoredSizeCalculator.keptItems(matched)
    }

    public init(groups: [ResidualGroup]) {
        let nonempty = groups.filter { !$0.items.isEmpty }
        let summary = ResidualStoredSizeCalculator.summary(of: nonempty)
        self.groups = summary.groups
        self.totalSize = summary.totalSize
        self.reclaimableSize = summary.reclaimableSize
        self.totalItemCount = summary.groups.reduce(0) { $0 + $1.items.count }
    }

    init(
        groups: [ResidualGroup],
        totalSize: Int64,
        reclaimableSize: Int64,
        totalItemCount: Int
    ) {
        self.groups = groups.filter { !$0.items.isEmpty }
        self.totalSize = totalSize
        self.reclaimableSize = reclaimableSize
        self.totalItemCount = totalItemCount
    }
}

private enum ResidualStoredSizeCalculator {
    private struct ObjectKey: Hashable {
        let device: UInt64
        let inode: UInt64
    }

    struct Summary {
        let totalSize: Int64
        let reclaimableSize: Int64
    }

    struct GroupSummary {
        let groups: [ResidualGroup]
        let totalSize: Int64
        let reclaimableSize: Int64
    }

    static func summary(of items: [ResidualItem]) -> Summary {
        let result = selectedItems(in: [(groupIndex: 0, items: items)])
        return Summary(
            totalSize: result.reduce(0) { $0 + $1.item.size },
            reclaimableSize: result.reduce(0) {
                $0 + ($1.item.canBulkSelect ? $1.item.size : 0)
            }
        )
    }

    static func summary(of groups: [ResidualGroup]) -> GroupSummary {
        let selected = selectedItems(in: groups.enumerated().map {
            (groupIndex: $0.offset, items: $0.element.items)
        })
        var totals = Array(repeating: Int64(0), count: groups.count)
        var reclaimable = Array(repeating: Int64(0), count: groups.count)
        for selection in selected {
            totals[selection.groupIndex] += selection.item.size
            if selection.item.canBulkSelect {
                reclaimable[selection.groupIndex] += selection.item.size
            }
        }
        let rebuilt = groups.enumerated().map { index, group in
            ResidualGroup(
                id: group.id,
                label: group.label,
                items: group.items,
                totalSize: totals[index],
                reclaimableSize: reclaimable[index]
            )
        }
        return GroupSummary(
            groups: rebuilt,
            totalSize: totals.reduce(0, +),
            reclaimableSize: reclaimable.reduce(0, +)
        )
    }

    private static func selectedItems(
        in groups: [(groupIndex: Int, items: [ResidualItem])]
    ) -> [(groupIndex: Int, item: ResidualItem)] {
        let indexed = groups.flatMap { group in
            group.items.map { (groupIndex: group.groupIndex, item: $0) }
        }
        let sorted = indexed.sorted {
            let lhsDepth = ($0.item.path as NSString).pathComponents.count
            let rhsDepth = ($1.item.path as NSString).pathComponents.count
            if lhsDepth != rhsDepth { return lhsDepth < rhsDepth }
            if $0.item.path != $1.item.path { return $0.item.path < $1.item.path }
            return $0.groupIndex < $1.groupIndex
        }
        var roots: [String] = []
        var identities: Set<ObjectKey> = []
        var result: [(groupIndex: Int, item: ResidualItem)] = []
        for selection in sorted {
            let item = selection.item
            if roots.contains(where: { TraversalRootPlanner.contains($0, path: item.path) }) {
                continue
            }
            if let identity = item.fileIdentity {
                let key = ObjectKey(device: identity.device, inode: identity.inode)
                guard identities.insert(key).inserted else { continue }
            }
            roots.append(item.path)
            result.append(selection)
        }
        return result
    }

    static func keptItems(_ items: [ResidualItem]) -> [ResidualItem] {
        selectedItems(in: [(groupIndex: 0, items: items)]).map(\.item)
    }
}

/// 卸载意图。`.application` 在应用本体未移除时不删除残留。
public enum UninstallMode: Sendable, Equatable {
    case application
    case residualsOnly
}

public struct UninstallReport: Sendable {
    public let appName: String
    public let appRemoved: Bool
    public let residualsRemoved: Int
    public let appFailure: FailedItem?
    public let residualFailures: [FailedItem]
    private let legacyFailureCount: Int?
    public var failures: Int {
        legacyFailureCount ?? (appFailure == nil ? 0 : 1) + residualFailures.count
    }
    /// 已移入废纸篓的大小。移到废纸篓并未真正释放磁盘空间，
    /// 需要用户清空废纸篓后才释放，因此不命名为"已释放"。
    public let bytesMovedToTrash: Int64

    public init(
        appName: String, appRemoved: Bool, residualsRemoved: Int,
        failures: Int, bytesMovedToTrash: Int64
    ) {
        self.appName = appName
        self.appRemoved = appRemoved
        self.residualsRemoved = residualsRemoved
        self.appFailure = nil
        self.residualFailures = []
        self.legacyFailureCount = failures
        self.bytesMovedToTrash = bytesMovedToTrash
    }

    public init(
        appName: String,
        appRemoved: Bool,
        residualsRemoved: Int,
        appFailure: FailedItem?,
        residualFailures: [FailedItem],
        bytesMovedToTrash: Int64
    ) {
        self.appName = appName
        self.appRemoved = appRemoved
        self.residualsRemoved = residualsRemoved
        self.appFailure = appFailure
        self.residualFailures = residualFailures
        self.legacyFailureCount = nil
        self.bytesMovedToTrash = bytesMovedToTrash
    }

    /// 报告页标题。有成功项且没有失败是“已卸载”，两者都有是“部分完成”，没有任何成功项是“未能卸载”。
    public var completionTitle: String {
        let removedSomething = appRemoved || residualsRemoved > 0
        let failureCount = legacyFailureCount
            ?? (appFailure == nil ? 0 : 1) + residualFailures.count
        if !removedSomething {
            return "未能卸载"
        }
        if failureCount > 0 {
            return "部分完成"
        }
        return "已卸载"
    }
}
