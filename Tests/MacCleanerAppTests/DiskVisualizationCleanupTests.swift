import Foundation
import Testing
import MacCleanerCore
@testable import DevClean

@MainActor
@Suite("磁盘可视化清理")
struct DiskVisualizationCleanupTests {
    @Test("删除节点后导航栈上的祖先一起变小")
    func trashShrinksAncestorsOnTheStack() {
        let leaf = DirectoryNode(name: "leaf", path: "/root/a/leaf", size: 10, isDirectory: false)
        let child = DirectoryNode(name: "a", path: "/root/a", size: 40, children: [leaf])
        let root = DirectoryNode(name: "root", path: "/root", size: 100, children: [child])
        let trasher = RecordingDiskTrasher()
        let viewModel = DiskVisualizationViewModel(
            builder: ScriptedTreeBuilder(),
            rootPath: "/root",
            trasher: trasher
        )
        viewModel.navigationStack = [root, child]

        let error = viewModel.moveToTrash(TreemapTile(node: leaf, rect: .zero, depth: 1, colorIndex: 0))

        #expect(error == nil)
        #expect(trasher.paths == ["/root/a/leaf"])
        #expect(trasher.roots == ["/root"])
        #expect(viewModel.navigationStack.map(\.size) == [90, 30])
        #expect(viewModel.navigationStack[1].children.isEmpty)
    }

    @Test("删除被拒绝时树保持原样")
    func refusedTrashLeavesTheTree() {
        let child = DirectoryNode(name: "a", path: "/root/a", size: 40, isDirectory: false)
        let root = DirectoryNode(name: "root", path: "/root", size: 40, children: [child])
        let trasher = RecordingDiskTrasher()
        trasher.error = "受保护"
        let viewModel = DiskVisualizationViewModel(
            builder: ScriptedTreeBuilder(),
            rootPath: "/root",
            trasher: trasher
        )
        viewModel.navigationStack = [root]

        #expect(viewModel.moveToTrash(TreemapTile(node: child, rect: .zero, depth: 0, colorIndex: 0)) == "受保护")
        #expect(viewModel.currentNode?.size == 40)
        #expect(viewModel.currentNode?.children.count == 1)
    }

    @Test("重新扫描和选择目录都从新的根开始")
    func rescanAndChosenDirectoryRebuild() async {
        let builder = ScriptedTreeBuilder()
        let viewModel = DiskVisualizationViewModel(
            builder: builder,
            rootPath: "/root",
            trasher: RecordingDiskTrasher()
        )
        viewModel.rescan()
        viewModel.useScanRoot("/tmp/chosen")
        for _ in 0..<30 where builder.startCount < 2 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(builder.startCount == 2)
        #expect(viewModel.rootPath == "/tmp/chosen")
        viewModel.leave()
    }
}

private final class RecordingDiskTrasher: DiskEntryTrashing, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedPaths: [String] = []
    private var recordedRoots: [String] = []
    var error: String?

    var paths: [String] { snapshot(\.recordedPaths) }
    var roots: [String] { snapshot(\.recordedRoots) }

    func moveToTrash(path: String, allowedRoot: String) -> String? {
        record(path: path, root: allowedRoot)
        return error
    }

    private func record(path: String, root: String) {
        lock.lock()
        recordedPaths.append(path)
        recordedRoots.append(root)
        lock.unlock()
    }

    private func snapshot(_ keyPath: KeyPath<RecordingDiskTrasher, [String]>) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return self[keyPath: keyPath]
    }
}
