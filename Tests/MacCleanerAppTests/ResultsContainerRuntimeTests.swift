import Foundation
import Testing
import MacCleanerCore
@testable import DevClean

/// M5：容器运行时说明条目不可勾选；清理摘要带上宿主机磁盘说明。
@MainActor
@Suite("Results container runtime items")
struct ResultsContainerRuntimeTests {
    private func runtimeItem(_ suffix: String, subcategory: String, tags: [String]) -> CleanableItem {
        CleanableItem(
            path: "docker-context:colima/\(suffix)",
            displayName: suffix,
            size: suffix == "volumes" ? 0 : 1_000,
            category: .docker,
            subcategory: subcategory,
            evidenceTags: ["container", "docker", "colima"] + tags
        )
    }

    private var volumes: CleanableItem {
        runtimeItem("volumes", subcategory: "container-runtime:volumes", tags: ["docker-volumes", "informational"])
    }

    private var stopped: CleanableItem {
        runtimeItem("runtime", subcategory: "container-runtime:stopped", tags: ["runtime-stopped", "informational"])
    }

    private var unusedImages: CleanableItem {
        runtimeItem("unused-images", subcategory: "container-runtime:unused-images", tags: ["unused-images"])
    }

    private func makeViewModel(_ items: [CleanableItem]) -> ResultsViewModel {
        ResultsViewModel(
            results: [ScanResult(module: .docker, items: items)],
            aiService: RecordingAIService()
        )
    }

    @Test("数据卷与未运行的运行时说明条目不可勾选")
    func informationalItemsCannotBeSelected() {
        let items = [volumes, stopped]
        let viewModel = makeViewModel(items)

        for item in items {
            #expect(!viewModel.isSelectable(item))
            viewModel.toggleItem(item)
            #expect(!viewModel.isSelected(item))
        }
        viewModel.selectAllEligible()
        #expect(viewModel.selectedCount == 0)
    }

    @Test("全部未使用镜像可以逐项勾选")
    func actionItemCanBeToggled() {
        let item = unusedImages
        let viewModel = makeViewModel([item, volumes])

        #expect(viewModel.isSelectable(item))
        viewModel.toggleItem(item)
        #expect(viewModel.isSelected(item))
    }

    @Test("清理摘要合并各模块报告的说明")
    func cleanupSummaryCarriesNotes() {
        let report = CleanupReport(
            module: .docker,
            deletedItems: [.runtimePruned(path: "docker-context:colima/build-cache", expectedSize: 10, reclaimedBytes: 8)],
            notes: ["colima：Colima 虚拟机磁盘宿主机占用 10 GB → 9 GB"]
        )
        let summary = CleanupSummary(reports: [report], dryRun: false)
        #expect(summary.notes == report.notes)
        #expect(summary.actualFreed == 8)
        #expect(!summary.freedIsEstimated)
        #expect(summary.primarySizeLabel == CleanupAccountingCopy.measuredFreedLabel)
    }

    @Test("虚拟路径的容器条目不提供在访达中显示")
    func virtualPathsCannotBeRevealed() {
        #expect(!ItemRowView.canReveal(path: ContainerRuntimeItem.path(context: "colima", action: .buildCache)))
        #expect(ItemRowView.canReveal(path: "/Users/someone/.docker/buildx"))
    }

    @Test("分组列表按所选排序方式排列：大小降序，相关度保持扫描顺序")
    func groupedItemsFollowSortMode() {
        let small = CleanableItem(path: "/tmp/a", displayName: "a", size: 10, category: .docker)
        let large = CleanableItem(path: "/tmp/b", displayName: "b", size: 30, category: .docker)
        let middle = CleanableItem(path: "/tmp/c", displayName: "c", size: 20, category: .docker)
        let result = ScanResult(module: .docker, items: [small, large, middle])
        let viewModel = ResultsViewModel(results: [result], aiService: RecordingAIService())

        #expect(viewModel.orderedItems(for: result).map(\.path) == ["/tmp/a", "/tmp/b", "/tmp/c"])

        viewModel.sortMode = .size
        #expect(viewModel.orderedItems(for: result).map(\.path) == ["/tmp/b", "/tmp/c", "/tmp/a"])
    }

    @Test("构建缓存没有文件身份，仍会被全选本模块选中")
    func moduleSelectAllIncludesBuildCache() {
        let buildCache = CleanableItem(
            path: ContainerRuntimeItem.path(context: "default", action: .buildCache),
            displayName: "构建缓存",
            size: 1_000,
            category: .docker,
            subcategory: ContainerRuntimeItem.subcategoryPrefix + ContainerPruneAction.buildCache.rawValue,
            evidenceTags: ["container", "docker", "build-cache"]
        )
        let viewModel = makeViewModel([buildCache])

        viewModel.toggleModule(.docker)

        #expect(buildCache.fileIdentity == nil)
        #expect(viewModel.isSelected(buildCache))
    }

    @Test("符号链接和无身份的普通文件不能勾选")
    func toggleRefusesNonExecutableFiles() {
        let link = CleanableItem(
            path: "/tmp/results-link",
            displayName: "link",
            size: 10,
            category: .developerCaches,
            fileIdentity: FileIdentity(device: 1, inode: 19, kind: .symbolicLink)
        )
        let plain = CleanableItem(
            path: "/tmp/results-plain",
            displayName: "plain",
            size: 10,
            category: .developerCaches
        )
        let viewModel = ResultsViewModel(
            results: [ScanResult(module: .developerCaches, items: [link, plain])],
            aiService: RecordingAIService()
        )

        viewModel.toggleItem(link)
        viewModel.toggleItem(plain)

        #expect(!CleanupSelectionPolicy.isExecutable(link))
        #expect(!CleanupSelectionPolicy.isExecutable(plain))
        #expect(!viewModel.isSelected(link))
        #expect(!viewModel.isSelected(plain))
    }

    @Test("不可执行说明与有没有 AI 结论无关")
    func notExecutableExplanationIgnoresAssessment() {
        let message = "本地安全校验未通过，无法执行"
        #expect(ItemRowView.notExecutableExplanation(isLocallyExecutable: false, hasAssessment: false) == message)
        #expect(ItemRowView.notExecutableExplanation(isLocallyExecutable: false, hasAssessment: true) == message)
        #expect(ItemRowView.notExecutableExplanation(isLocallyExecutable: true, hasAssessment: true) == nil)
        #expect(ItemRowView.notExecutableExplanation(isLocallyExecutable: true, hasAssessment: false) == nil)
    }
}
