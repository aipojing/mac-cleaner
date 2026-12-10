import Foundation
import Testing
@testable import MacCleanerCore

@Suite("清理确认去向")
struct CleanupConfirmationTests {
    @Test("每个模块的去向与 clean 使用的方式一致", arguments: ModuleIdentifier.allCases)
    func dispositionMatchesModuleClean(module: ModuleIdentifier) {
        let item = CleanableItem(
            path: "/tmp/\(module.rawValue)",
            displayName: module.rawValue,
            size: 10,
            category: module
        )
        #expect(CleanupDispositionCatalog.disposition(of: item) == expectedDisposition(module))
    }

    @Test("混合选择分成永久删除和废纸篓，数量与大小和结果页口径一致")
    func mixedSelectionSplitsIntoTwoGroups() {
        let xcode = item(path: "/x", name: "DerivedData", size: 100, category: .xcode)
        let cache = item(path: "/c", name: "Caches", size: 40, category: .applicationCaches)
        let known = [xcode, cache]
        let model = CleanupConfirmation(items: known, allKnownItems: known)

        #expect(model.permanent.items.map(\.path) == ["/x"])
        #expect(model.permanent.count == 1)
        #expect(model.permanent.totalBytes == 100)
        #expect(model.trash.items.map(\.path) == ["/c"])
        #expect(model.trash.count == 1)
        #expect(model.trash.totalBytes == 40)
        let pageTotal = PhysicalSizeCalculator.estimatedReclaimableBytes(
            selected: known,
            allKnownItems: known
        )
        #expect(model.permanent.totalBytes + model.trash.totalBytes == pageTotal)
    }

    @Test("永久删除的受限条目需要额外确认，仅废纸篓的受限条目不需要")
    func permanentRestrictedItemsNeedAcknowledgement() {
        let permanent = item(
            path: "/x",
            name: "中断残留",
            size: 8,
            category: .xcode,
            tags: [InterruptedCleanupManifest.tag]
        )
        let blocked = CleanupConfirmation(items: [permanent], allKnownItems: [permanent])
        #expect(blocked.requiresAcknowledgement)
        #expect(blocked.permanent.isRestricted(permanent))
        #expect(blocked.canConfirm(acknowledged: false) == false)
        #expect(blocked.canConfirm(acknowledged: true))

        let trashed = item(
            path: "/vm",
            name: "disk.img",
            size: 8,
            category: .largeFiles,
            tags: [LargeFileClassifier.vmDiskTag]
        )
        let open = CleanupConfirmation(items: [trashed], allKnownItems: [trashed])
        #expect(open.requiresAcknowledgement == false)
        #expect(open.trash.isRestricted(trashed))
        #expect(open.canConfirm(acknowledged: false))
    }

    private func expectedDisposition(_ module: ModuleIdentifier) -> CleanupDisposition {
        switch module {
        case .applicationCaches, .aiToolCaches, .largeFiles, .duplicateFiles:
            return .trash
        case .developerCaches, .iosSimulators, .xcode, .projectArtifacts,
             .docker, .systemLogs, .androidSDK:
            return .permanent
        }
    }

    private func item(
        path: String,
        name: String,
        size: Int64,
        category: ModuleIdentifier,
        tags: [String] = []
    ) -> CleanableItem {
        CleanableItem(
            path: path,
            displayName: name,
            size: size,
            category: category,
            evidenceTags: tags,
            allocatedSize: size
        )
    }
}
