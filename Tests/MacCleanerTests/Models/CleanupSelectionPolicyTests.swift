import Testing
@testable import MacCleanerCore

@Suite("Cleanup selection policy")
struct CleanupSelectionPolicyTests {
    @Test("初始状态不选择任何项")
    func initialSelectionIsEmpty() {
        let items = [
            CleanableItem(
                path: "/tmp/a",
                displayName: "a",
                size: 10,
                category: .developerCaches
            ),
            CleanableItem(
                path: "/tmp/b",
                displayName: "b",
                size: 20,
                category: .systemLogs
            ),
        ]

        #expect(CleanupSelectionPolicy.initialSelection(from: items).isEmpty)
    }

    @Test("用户点击全选才返回可执行项")
    func explicitSelectAllUsesEligibility() {
        let items = [
            CleanableItem(
                path: "/tmp/a",
                displayName: "a",
                size: 10,
                category: .developerCaches
            ),
            CleanableItem(
                path: "/",
                displayName: "root",
                size: 20,
                category: .systemLogs
            ),
        ]

        let ids = CleanupSelectionPolicy.selectAll(
            from: items,
            isEligible: { $0.path != "/" }
        )

        #expect(ids == Set([items[0].id]))
    }

    @Test("普通应用缓存只有明确安装归属可批量选择")
    func applicationCachesRequireInstalledOwnershipForBulkSelection() {
        let installed = CleanableItem(
            path: "/tmp/installed",
            displayName: "Installed",
            size: 10,
            category: .applicationCaches,
            evidenceTags: ["application-cache", "installed-application"]
        )
        let systemManaged = CleanableItem(
            path: "/tmp/system",
            displayName: "System",
            size: 20,
            category: .applicationCaches,
            evidenceTags: ["application-cache", "system-managed"]
        )
        let shared = CleanableItem(
            path: "/tmp/shared",
            displayName: "Shared",
            size: 30,
            category: .applicationCaches,
            evidenceTags: ["application-cache", "shared-association"]
        )
        let unknown = CleanableItem(
            path: "/tmp/unknown",
            displayName: "Unknown",
            size: 40,
            category: .applicationCaches,
            evidenceTags: ["application-cache", "unknown"]
        )
        let developer = CleanableItem(
            path: "/tmp/developer",
            displayName: "Developer",
            size: 50,
            category: .developerCaches,
            evidenceTags: ["cache", "developer-tool"]
        )

        #expect(CleanupSelectionPolicy.isBulkEligible(installed))
        #expect(!CleanupSelectionPolicy.isBulkEligible(systemManaged))
        #expect(!CleanupSelectionPolicy.isBulkEligible(shared))
        #expect(!CleanupSelectionPolicy.isBulkEligible(unknown))
        #expect(CleanupSelectionPolicy.isBulkEligible(developer))

        let selected = CleanupSelectionPolicy.selectAll(
            from: [installed, systemManaged, shared, unknown, developer],
            isEligible: { _ in true }
        )
        #expect(selected == Set([installed.id, developer.id]))
    }

    @Test("虚拟运行时条目可执行，符号链接和无身份的普通文件不可执行")
    func executableFollowsIdentityAndRuntimeReference() {
        let buildCache = CleanableItem(
            path: ContainerRuntimeItem.path(context: "default", action: .buildCache),
            displayName: "构建缓存",
            size: 100,
            category: .docker,
            subcategory: ContainerRuntimeItem.subcategoryPrefix + ContainerPruneAction.buildCache.rawValue,
            evidenceTags: ["container", "docker", "build-cache"]
        )
        let link = CleanableItem(
            path: "/tmp/link",
            displayName: "link",
            size: 10,
            category: .developerCaches,
            fileIdentity: FileIdentity(device: 1, inode: 9, kind: .symbolicLink)
        )
        let plain = CleanableItem(
            path: "/tmp/plain",
            displayName: "plain",
            size: 10,
            category: .developerCaches
        )
        let directory = CleanableItem(
            path: "/tmp/dir",
            displayName: "dir",
            size: 10,
            category: .developerCaches,
            fileIdentity: FileIdentity(device: 1, inode: 10, kind: .directory)
        )

        #expect(ContainerRuntimeItem.reference(of: buildCache) != nil)
        #expect(buildCache.fileIdentity == nil)
        #expect(CleanupSelectionPolicy.isExecutable(buildCache))
        #expect(!CleanupSelectionPolicy.isExecutable(link))
        #expect(!CleanupSelectionPolicy.isExecutable(plain))
        #expect(CleanupSelectionPolicy.isExecutable(directory))
    }
}
