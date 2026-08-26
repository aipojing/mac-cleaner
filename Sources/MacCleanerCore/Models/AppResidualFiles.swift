import Foundation

struct ResidualPhysicalAllocation: Sendable, Equatable {
    let path: String
    let identity: FileIdentity
    let allocatedBytes: Int64
    let linkCount: UInt64
}

public struct ResidualGroup: Identifiable, Sendable {
    public let id: String  // location key
    public let label: String
    public let items: [ResidualItem]

    public var totalSize: Int64 {
        ResidualPhysicalSizeCalculator.totalSize(of: items)
    }

    public init(id: String, label: String, items: [ResidualItem]) {
        self.id = id
        self.label = label
        self.items = items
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
    let physicalAllocations: [ResidualPhysicalAllocation]

    public var canBulkSelect: Bool {
        ownership == .exclusive && fileIdentity != nil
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
            evidence: [],
            physicalAllocations: []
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
        self.init(
            path: path,
            name: name,
            size: size,
            fileIdentity: fileIdentity,
            ownership: ownership,
            associatedApplicationKeys: associatedApplicationKeys,
            evidence: evidence,
            physicalAllocations: []
        )
    }

    init(
        path: String,
        name: String,
        size: Int64,
        fileIdentity: FileIdentity?,
        ownership: ResidualOwnership,
        associatedApplicationKeys: Set<ApplicationCatalogKey>,
        evidence: [ResidualEvidence],
        physicalAllocations: [ResidualPhysicalAllocation]
    ) {
        self.id = UUID()
        self.path = path
        self.name = name
        self.size = size
        self.fileIdentity = fileIdentity
        self.ownership = ownership
        self.associatedApplicationKeys = associatedApplicationKeys
        self.evidence = evidence
        self.physicalAllocations = physicalAllocations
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
        evidence: [ResidualEvidence],
        physicalAllocations: [ResidualPhysicalAllocation]
    ) {
        self.id = id
        self.path = path
        self.name = name
        self.size = size
        self.fileIdentity = fileIdentity
        self.ownership = ownership
        self.associatedApplicationKeys = associatedApplicationKeys
        self.evidence = evidence
        self.physicalAllocations = physicalAllocations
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
            evidence: evidence,
            physicalAllocations: physicalAllocations
        )
    }
}

public struct AppResidualFiles: Sendable {
    public let groups: [ResidualGroup]

    public var totalSize: Int64 {
        ResidualPhysicalSizeCalculator.totalSize(of: groups.flatMap(\.items))
    }

    /// 当前可批量选择项预计能释放的物理空间。父子重叠与硬链接均按
    /// device/inode 集合级去重；常规文件仍有未覆盖硬链接时不计入。
    public var reclaimableSize: Int64 {
        ResidualPhysicalSizeCalculator.reclaimableSize(of: groups.flatMap(\.items))
    }

    public var isEmpty: Bool {
        groups.allSatisfy(\.items.isEmpty)
    }

    public var totalItemCount: Int {
        groups.reduce(0) { $0 + $1.items.count }
    }

    public init(groups: [ResidualGroup]) {
        self.groups = groups.filter { !$0.items.isEmpty }
    }
}

private enum ResidualPhysicalSizeCalculator {
    private struct ObjectKey: Hashable {
        let device: UInt64
        let inode: UInt64
    }

    private struct ObjectSummary {
        var allocatedBytes: Int64
        var linkCount: UInt64
        var paths: Set<String>
    }

    static func totalSize(of items: [ResidualItem]) -> Int64 {
        let recorded = items.flatMap(\.physicalAllocations)
        guard !recorded.isEmpty else { return fallbackTotal(of: items) }
        return summarize(recorded).values.reduce(0) { $0 + $1.allocatedBytes }
            + fallbackTotal(of: items.filter(\.physicalAllocations.isEmpty))
    }

    static func reclaimableSize(of items: [ResidualItem]) -> Int64 {
        let selectable = items.filter(\.canBulkSelect)
        let recorded = selectable.flatMap(\.physicalAllocations)
        guard !recorded.isEmpty else { return fallbackTotal(of: selectable) }
        let recordedSize = summarize(recorded).values.reduce(Int64(0)) { total, object in
            if object.linkCount > 1, UInt64(object.paths.count) < object.linkCount {
                return total
            }
            return total + object.allocatedBytes
        }
        return recordedSize + fallbackTotal(of: selectable.filter(\.physicalAllocations.isEmpty))
    }

    private static func summarize(
        _ allocations: [ResidualPhysicalAllocation]
    ) -> [ObjectKey: ObjectSummary] {
        var result: [ObjectKey: ObjectSummary] = [:]
        for allocation in allocations {
            let key = ObjectKey(
                device: allocation.identity.device,
                inode: allocation.identity.inode
            )
            var summary = result[key] ?? ObjectSummary(
                allocatedBytes: 0,
                linkCount: 1,
                paths: []
            )
            summary.allocatedBytes = max(summary.allocatedBytes, allocation.allocatedBytes)
            summary.linkCount = max(summary.linkCount, allocation.linkCount)
            summary.paths.insert(allocation.path)
            result[key] = summary
        }
        return result
    }

    private static func fallbackTotal(of items: [ResidualItem]) -> Int64 {
        let sorted = items.sorted {
            let lhsDepth = ($0.path as NSString).pathComponents.count
            let rhsDepth = ($1.path as NSString).pathComponents.count
            return lhsDepth == rhsDepth ? $0.path < $1.path : lhsDepth < rhsDepth
        }
        var roots: [String] = []
        var identities: Set<ObjectKey> = []
        var total: Int64 = 0
        for item in sorted {
            if roots.contains(where: { TraversalRootPlanner.contains($0, path: item.path) }) {
                continue
            }
            if let identity = item.fileIdentity {
                let key = ObjectKey(device: identity.device, inode: identity.inode)
                guard identities.insert(key).inserted else { continue }
            }
            roots.append(item.path)
            total += item.size
        }
        return total
    }
}

public struct UninstallReport: Sendable {
    public let appName: String
    public let appRemoved: Bool
    public let residualsRemoved: Int
    public let failures: Int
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
        self.failures = failures
        self.bytesMovedToTrash = bytesMovedToTrash
    }
}
