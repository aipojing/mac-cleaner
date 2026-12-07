import Foundation

public struct ScanResult: Sendable {
    public let module: ModuleIdentifier
    public let items: [CleanableItem]
    public let scanDuration: TimeInterval
    /// 扫描中未能读取或被丢弃的位置；默认空数组。
    public let issues: [ScanIssue]

    public init(
        module: ModuleIdentifier,
        items: [CleanableItem],
        scanDuration: TimeInterval = 0,
        issues: [ScanIssue] = []
    ) {
        self.module = module
        self.items = items
        self.scanDuration = scanDuration
        self.issues = issues
    }

    /// 全部过滤后候选的物理占用：按 (device, inode) 去重，
    /// 同一硬链接对象只计一次；无身份条目逐项计入；
    /// 被集合内另一条目路径覆盖的条目（父子条目）不重复计数。
    public var totalSize: Int64 {
        PhysicalSizeCalculator.uniqueAllocatedBytes(in: items)
    }
}
