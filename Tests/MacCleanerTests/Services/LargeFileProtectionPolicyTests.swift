import Foundation
import Testing
@testable import MacCleanerCore

/// A2.2 执行层约束：大文件模块的受保护子树与失败信息。
@Suite("Large file protected subtrees")
struct LargeFileProtectionPolicyTests {
    private static let home = "/Users/test"
    private static let zonePaths = [
        "/Users/test/.colima",
        "/Users/test/.lima",
        "/Users/test/.orbstack",
        "/Users/test/.cache/huggingface/hub",
    ]

    @Test("A2.2 largeFiles 策略包含四个受保护子树")
    func largeFilesPolicyProtectsZones() {
        let policy = DeletionPolicyCatalog(home: Self.home).policy(for: .largeFiles)
        for path in Self.zonePaths {
            #expect(policy.protectedSubtrees.contains(path), "缺少受保护子树 \(path)")
        }
        #expect(Set(policy.delegatedSubtrees.map(\.path)) == Set(Self.zonePaths))
    }

    @Test("A2.2 受保护子树只作用于大文件模块，专门模块不受影响")
    func otherModulesUnaffected() {
        let catalog = DeletionPolicyCatalog(home: Self.home)
        for module in ModuleIdentifier.allCases where module != .largeFiles {
            let policy = catalog.policy(for: module)
            #expect(policy.delegatedSubtrees.isEmpty, "\(module) 不应有转交子树")
            for path in Self.zonePaths {
                #expect(!policy.protectedSubtrees.contains(path), "\(module) 不应保护 \(path)")
            }
        }
    }

    @Test("A2.2 受保护子树归属：容器运行时目录归 Docker，模型缓存归 AI 工具缓存")
    func zoneOwners() {
        let zones = LargeFileProtection.zones(home: Self.home)
        let owners = Dictionary(uniqueKeysWithValues: zones.map { ($0.path, $0.ownerModule) })
        #expect(owners["/Users/test/.colima"] == .docker)
        #expect(owners["/Users/test/.lima"] == .docker)
        #expect(owners["/Users/test/.orbstack"] == .docker)
        #expect(owners["/Users/test/.cache/huggingface/hub"] == .aiToolCaches)
    }

    @Test("A2.2 按路径组件边界查找所属受保护子树")
    func zoneLookup() {
        #expect(LargeFileProtection.zone(containing: "/Users/test/.colima/_lima/_disks/x/datadisk", home: Self.home)?.ownerModule == .docker)
        #expect(LargeFileProtection.zone(containing: "/Users/test/.cache/huggingface/hub/models--a/blobs/x", home: Self.home)?.ownerModule == .aiToolCaches)
        #expect(LargeFileProtection.zone(containing: "/Users/test/.colima2/disk", home: Self.home) == nil)
        #expect(LargeFileProtection.zone(containing: "/Users/test/Downloads/big.bin", home: Self.home) == nil)
        #expect(LargeFileProtection.zone(containing: "/Users/test/.colima", home: Self.home) != nil)
    }

    @Test("A2.2 Deleter 拒绝受保护子树内的大文件：unsafeTarget + 指向专门模块的信息")
    func deleterRejectsWithOwnerMessage() throws {
        let home = try TemporaryHome.fixture(files: [".lima/default/diffdisk": "disk"])
        defer { home.remove() }
        let path = home.path(".lima/default/diffdisk")
        let item = CleanableItem(
            path: path, displayName: "diffdisk", size: 4, category: .largeFiles
        ).recordingIdentity(via: POSIXFileIdentityProvider())

        let report = Deleter(policyCatalog: DeletionPolicyCatalog(home: home.path))
            .delete(items: [item], module: .largeFiles, dryRun: false, useTrash: false)

        let failure = try #require(report.failedItems.first)
        #expect(failure.reason == .unsafeTarget)
        #expect(failure.error.contains("Docker"))
        #expect(FileManager.default.fileExists(atPath: path))
    }

    @Test("A2.2 系统受保护子树的失败信息保持不变")
    func systemSubtreeMessageUnchanged() {
        let item = CleanableItem(
            path: "/System/Library/CoreServices/SystemVersion.plist",
            displayName: "SystemVersion.plist", size: 1, category: .largeFiles
        ).recordingIdentity(via: POSIXFileIdentityProvider())
        let report = Deleter().delete(items: [item], module: .largeFiles, dryRun: true)
        #expect(report.failedItems.first?.error == "目标位于受保护的系统目录内")
    }
}
