import Foundation
import Testing
import MacCleanerCore
@testable import DevClean

/// M2：结果列表对受保护子树下的大文件条目禁用勾选并给出说明。
@MainActor
@Suite("Results large-file protection")
struct ResultsLargeFileProtectionTests {
    private static let home = "/Users/fixture"

    private func largeFile(_ relative: String, tag: String) -> CleanableItem {
        CleanableItem(
            path: "\(Self.home)/\(relative)", displayName: relative, size: 100,
            category: .largeFiles, evidenceTags: ["large-file", tag],
            fileIdentity: FileIdentity(device: 1, inode: UInt64(relative.count), kind: .regularFile)
        )
    }

    private func makeViewModel(_ items: [CleanableItem]) -> ResultsViewModel {
        ResultsViewModel(
            results: [ScanResult(module: .largeFiles, items: items)],
            aiService: RecordingAIService(),
            largeFileProtectedZones: LargeFileProtection.zones(home: Self.home)
        )
    }

    @Test("~/.colima 下的条目不可勾选，并给出指向专门模块的说明")
    func colimaItemCannotBeSelected() throws {
        let disk = largeFile(".colima/_lima/_disks/x/datadisk", tag: "vm-disk")
        let viewModel = makeViewModel([disk])

        let zone = try #require(viewModel.protectedZone(for: disk))
        #expect(zone.ownerModule == .docker)

        viewModel.toggleItem(disk)
        #expect(!viewModel.isSelected(disk))
        #expect(viewModel.selectedCount == 0)
    }

    @Test("HuggingFace hub 下的条目同样不可勾选")
    func huggingFaceItemCannotBeSelected() {
        let blob = largeFile(".cache/huggingface/hub/models--a--b/blobs/x", tag: "model-weights")
        let viewModel = makeViewModel([blob])

        #expect(viewModel.protectedZone(for: blob)?.ownerModule == .aiToolCaches)
        viewModel.toggleItem(blob)
        #expect(!viewModel.isSelected(blob))
    }

    @Test("受保护子树之外的大文件照常勾选，全选不包含受保护条目")
    func ordinaryItemsSelectable() {
        let disk = largeFile(".colima/default/diffdisk", tag: "vm-disk")
        let movie = largeFile("Movies/a.mov", tag: "user-file")
        let viewModel = makeViewModel([disk, movie])

        #expect(viewModel.protectedZone(for: movie) == nil)
        viewModel.toggleItem(movie)
        #expect(viewModel.isSelected(movie))

        viewModel.deselectAll()
        viewModel.selectAllEligible()
        #expect(viewModel.isSelected(movie))
        #expect(!viewModel.isSelected(disk))

        viewModel.deselectAll()
        viewModel.toggleModule(.largeFiles)
        #expect(viewModel.isSelected(movie))
        #expect(!viewModel.isSelected(disk))
    }

    @Test("其他模块的同路径条目不受大文件受保护子树影响")
    func otherModulesUnaffected() {
        let item = CleanableItem(
            path: "\(Self.home)/.cache/huggingface/hub/models--a--b", displayName: "models--a--b", size: 100,
            category: .aiToolCaches, fileIdentity: FileIdentity(device: 1, inode: 9, kind: .directory)
        )
        let viewModel = ResultsViewModel(
            results: [ScanResult(module: .aiToolCaches, items: [item])],
            aiService: RecordingAIService(),
            largeFileProtectedZones: LargeFileProtection.zones(home: Self.home)
        )
        #expect(viewModel.protectedZone(for: item) == nil)
        viewModel.toggleItem(item)
        #expect(viewModel.isSelected(item))
    }
}
