import Foundation
import Testing
import MacCleanerCore
@testable import DevClean

final class ScriptedTreeBuilder: DiskTreeBuilding, @unchecked Sendable {
    private let lock = NSLock()
    private var nodes: [DirectoryNode]
    private var starts = 0
    private var cancels = 0
    private var delay: Duration = .zero
    private var delays: [String: Duration] = [:]

    init(nodes: [DirectoryNode] = []) {
        self.nodes = nodes
    }

    func setDelay(_ delay: Duration, for path: String? = nil) {
        lock.lock()
        if let path {
            delays[path] = delay
        } else {
            self.delay = delay
        }
        lock.unlock()
    }

    var startCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return starts
    }

    var cancelCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return cancels
    }

    func buildTree(at path: String, maxDepth: Int) async -> DirectoryNode {
        lock.lock()
        starts += 1
        let scripted = nodes.isEmpty ? nil : nodes.removeFirst()
        let wait = delays[path] ?? delay
        lock.unlock()
        if wait > .zero {
            do {
                try await Task.sleep(for: wait)
            } catch {
                lock.lock()
                cancels += 1
                lock.unlock()
            }
        }
        if let scripted { return scripted }
        return DirectoryNode(
            name: (path as NSString).lastPathComponent,
            path: path,
            size: 4
        )
    }
}

@MainActor
@Suite("Disk visualization navigation")
struct DiskVisualizationNavigationTests {
    @Test("连续两次下钻只保留最后一次的结果")
    func rapidDrillsKeepOnlyTheLatestNode() async {
        let builder = ScriptedTreeBuilder()
        builder.setDelay(.milliseconds(500), for: "/slow")
        builder.setDelay(.milliseconds(30), for: "/fast")
        let viewModel = DiskVisualizationViewModel(builder: builder, rootPath: "/root")
        viewModel.navigationStack = [
            DirectoryNode(name: "root", path: "/root", size: 1)
        ]
        viewModel.drillInto(tile(path: "/slow"))
        viewModel.drillInto(tile(path: "/fast"))
        try? await Task.sleep(for: .milliseconds(700))
        #expect(viewModel.navigationStack.map(\.path) == ["/root", "/fast"])
        viewModel.leave()
    }

    @Test("离开页面取消构建任务")
    func leavingCancelsTheBuild() async {
        let builder = ScriptedTreeBuilder()
        builder.setDelay(.seconds(30))
        let viewModel = DiskVisualizationViewModel(builder: builder, rootPath: "/root")
        viewModel.loadRoot()
        try? await Task.sleep(for: .milliseconds(40))
        viewModel.leave()
        for _ in 0..<20 where builder.cancelCount == 0 {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(builder.cancelCount == 1)
        #expect(viewModel.navigationStack.isEmpty)
    }

    @Test("下钻两层以内复用根遍历已经算出的目录")
    func drillsWithinTwoLevelsReuseTheRootTree() async {
        let grandchild = DirectoryNode(name: "g", path: "/root/child/grand", size: 3)
        let child = DirectoryNode(name: "child", path: "/root/child", size: 8, children: [grandchild])
        let root = DirectoryNode(name: "root", path: "/root", size: 8, children: [child])
        let builder = ScriptedTreeBuilder(nodes: [root])
        let viewModel = DiskVisualizationViewModel(builder: builder, rootPath: "/root")
        viewModel.loadRoot()
        for _ in 0..<20 where viewModel.isLoading {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(builder.startCount == 1)

        viewModel.drillInto(tile(node: child))
        viewModel.drillInto(tile(node: grandchild))
        #expect(builder.startCount == 1)
        #expect(viewModel.navigationStack.map(\.path) == ["/root", "/root/child", "/root/child/grand"])

        viewModel.drillInto(tile(path: "/root/child/grand/deeper"))
        for _ in 0..<20 where builder.startCount < 2 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(builder.startCount == 2)
        viewModel.leave()
    }

    private func tile(path: String) -> TreemapTile {
        tile(node: DirectoryNode(name: (path as NSString).lastPathComponent, path: path, size: 1))
    }

    private func tile(node: DirectoryNode) -> TreemapTile {
        TreemapTile(node: node, rect: .zero, depth: 0, colorIndex: 0)
    }
}
