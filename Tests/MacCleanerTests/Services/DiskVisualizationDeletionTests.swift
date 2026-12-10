import Foundation
import Testing
@testable import MacCleanerCore

@Suite("磁盘可视化删除边界")
struct DiskVisualizationDeletionTests {
    @Test("允许当前扫描根下的文件，拒绝扫描根本身、根外路径和受保护子树")
    func trashStaysInsideTheScanRoot() throws {
        let root = NSTemporaryDirectory() + "viz-\(UUID().uuidString)"
        let child = root + "/note.txt"
        let outside = NSTemporaryDirectory() + "viz-out-\(UUID().uuidString)"
        let secret = root + "/.colima/disk"
        try FileManager.default.createDirectory(atPath: root + "/.colima", withIntermediateDirectories: true)
        try Data("note".utf8).write(to: URL(fileURLWithPath: child))
        try Data("disk".utf8).write(to: URL(fileURLWithPath: secret))
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(atPath: root)
            try? FileManager.default.removeItem(atPath: outside)
        }

        let identities = POSIXFileIdentityProvider()
        let deleter = Deleter(policyCatalog: DiskVisualizationDeletionPolicy(scanRoot: root, home: root))

        let allowed = item(path: child, identity: try identities.identity(at: child))
        let allowedReport = deleter.delete(items: [allowed], module: .duplicateFiles, dryRun: true, useTrash: true)
        #expect(allowedReport.failedItems.isEmpty)
        #expect(allowedReport.deletedItems.count == 1)

        let rootItem = item(path: root, identity: try identities.identity(at: root))
        let rootReport = deleter.delete(items: [rootItem], module: .duplicateFiles, dryRun: true, useTrash: true)
        #expect(rootReport.deletedItems.isEmpty)
        #expect(!rootReport.failedItems.isEmpty)

        let outsideItem = item(path: outside, identity: try identities.identity(at: outside))
        let outsideReport = deleter.delete(items: [outsideItem], module: .duplicateFiles, dryRun: true, useTrash: true)
        #expect(outsideReport.deletedItems.isEmpty)

        let secretItem = item(path: secret, identity: try identities.identity(at: secret))
        let secretReport = deleter.delete(items: [secretItem], module: .duplicateFiles, dryRun: true, useTrash: true)
        #expect(secretReport.deletedItems.isEmpty)
        #expect(secretReport.failedItems.first?.error.contains("容器运行时") == true)
    }

    private func item(path: String, identity: FileIdentity) -> CleanableItem {
        CleanableItem(
            path: path,
            displayName: (path as NSString).lastPathComponent,
            size: 4,
            category: .duplicateFiles,
            fileIdentity: identity
        )
    }
}
