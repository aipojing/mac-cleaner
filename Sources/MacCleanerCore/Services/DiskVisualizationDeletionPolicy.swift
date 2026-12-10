import Foundation

/// 磁盘可视化的删除策略：只允许当前扫描根之内，系统目录和大文件受保护子树照常拒绝。
public struct DiskVisualizationDeletionPolicy: DeletionPolicyProviding {
    public let scanRoot: String
    public let home: String

    public init(scanRoot: String, home: String = DiskScanner.homeDirectory) {
        self.scanRoot = scanRoot
        self.home = home
    }

    public func policy(for module: ModuleIdentifier) -> DeletionPolicy {
        let zones = LargeFileProtection.zones(home: home)
        return DeletionPolicy(
            allowedRoots: [scanRoot],
            protectedExactPaths: ["/", home, scanRoot],
            protectedSubtrees: DeletionPolicyCatalog.baselineProtectedSubtrees + zones.map(\.path),
            rejectOnContentDrift: false,
            delegatedSubtrees: zones
        )
    }
}
