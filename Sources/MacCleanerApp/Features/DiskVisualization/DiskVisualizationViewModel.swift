import Foundation
import MacCleanerCore

protocol DiskTreeBuilding: Sendable {
    func buildTree(at path: String, maxDepth: Int) async -> DirectoryNode
}

extension DiskTreeBuilder: DiskTreeBuilding {}

@Observable
@MainActor
final class DiskVisualizationViewModel {
    var isLoading = false
    var navigationStack: [DirectoryNode] = []
    var hoveredTile: TreemapTile?

    private let builder: any DiskTreeBuilding
    private let trasher: any DiskEntryTrashing
    private(set) var rootPath: String
    private var buildTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    /// 当前根遍历已经带出的可复用层数。下钻两层以内直接用节点上的大小。
    private var reusableLevels = 0

    init(
        builder: any DiskTreeBuilding = DiskTreeBuilder(),
        rootPath: String = DiskScanner.homeDirectory,
        trasher: any DiskEntryTrashing = DeleterDiskEntryTrasher()
    ) {
        self.builder = builder
        self.trasher = trasher
        self.rootPath = rootPath
    }

    var currentNode: DirectoryNode? {
        navigationStack.last
    }

    var breadcrumbs: [DirectoryNode] {
        navigationStack
    }

    func loadRoot() {
        rescan()
    }

    /// 重新扫描当前根。生产环境的默认根仍是用户主目录，直到用户选择其他目录。
    func rescan() {
        reusableLevels = 2
        replaceStack(with: rootPath)
    }

    func useScanRoot(_ path: String) {
        rootPath = URL(fileURLWithPath: path).standardizedFileURL.path
        rescan()
    }

    /// 经 `Deleter` 把节点移入废纸篓。成功后从树上减掉它和所有祖先的大小。
    func moveToTrash(_ tile: TreemapTile) -> String? {
        guard !tile.isAggregate, !tile.path.isEmpty else { return "合并项不能单独删除" }
        if let error = trasher.moveToTrash(path: tile.path, allowedRoot: rootPath) {
            return error
        }
        navigationStack = navigationStack.map { $0.removingDescendant(at: tile.path) }
        if hoveredTile?.path == tile.path {
            hoveredTile = nil
        }
        return nil
    }

    func drillInto(_ tile: TreemapTile) {
        guard tile.isDirectory else { return }
        if reusableLevels > 0,
           let existing = currentNode?.children.first(where: { $0.path == tile.path }) {
            cancelBuild()
            reusableLevels -= 1
            navigationStack.append(existing)
            isLoading = false
            return
        }
        reusableLevels = 2
        appendNode(at: tile.path)
    }

    func navigateTo(index: Int) {
        cancelBuild()
        guard index >= 0, index < navigationStack.count else { return }
        navigationStack = Array(navigationStack.prefix(index + 1))
        reusableLevels = max(0, 2 - index)
        isLoading = false
    }

    /// 离开页面：取消进行中的遍历，并丢弃其后返回的结果。
    func leave() {
        cancelBuild()
        isLoading = false
    }

    private func cancelBuild() {
        generation &+= 1
        buildTask?.cancel()
        buildTask = nil
    }

    private func replaceStack(with path: String) {
        cancelBuild()
        let token = generation
        isLoading = true
        navigationStack = []
        buildTask = Task {
            let node = await builder.buildTree(at: path, maxDepth: 2)
            guard !Task.isCancelled, token == generation else { return }
            navigationStack = [node]
            isLoading = false
        }
    }

    private func appendNode(at path: String) {
        cancelBuild()
        let token = generation
        isLoading = true
        buildTask = Task {
            let node = await builder.buildTree(at: path, maxDepth: 2)
            guard !Task.isCancelled, token == generation else { return }
            navigationStack.append(node)
            isLoading = false
        }
    }
}
