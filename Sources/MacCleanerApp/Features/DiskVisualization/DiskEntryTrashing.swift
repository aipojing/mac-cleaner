import Foundation
import MacCleanerCore

protocol DiskEntryTrashing: Sendable {
    /// 成功返回 nil。失败返回给用户看的原因。
    func moveToTrash(path: String, allowedRoot: String) -> String?
}

struct DeleterDiskEntryTrasher: DiskEntryTrashing {
    func moveToTrash(path: String, allowedRoot: String) -> String? {
        let identities = POSIXFileIdentityProvider()
        let identity = try? identities.identity(at: path)
        let item = CleanableItem(
            path: path,
            displayName: (path as NSString).lastPathComponent,
            size: 0,
            category: .duplicateFiles,
            fileIdentity: identity
        )
        let deleter = Deleter(
            policyCatalog: DiskVisualizationDeletionPolicy(scanRoot: allowedRoot)
        )
        let report = deleter.delete(
            items: [item],
            module: .duplicateFiles,
            dryRun: false,
            useTrash: true
        )
        if let failure = report.failedItems.first {
            return failure.error
        }
        guard !report.deletedItems.isEmpty else { return "未能移入废纸篓" }
        return nil
    }
}
