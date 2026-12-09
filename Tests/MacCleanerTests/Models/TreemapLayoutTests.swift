import CoreGraphics
import Foundation
import Testing
@testable import MacCleanerCore

@Suite("矩形树图布局")
struct TreemapLayoutTests {
    @Test("矩形互不重叠，铺满画布，面积与权重成比例")
    func rectanglesCoverTheCanvasInProportion() {
        let weights = [8.0, 5, 3, 2, 1]
        let canvas = CGRect(x: 0, y: 0, width: 800, height: 600)
        let rects = TreemapLayout.rectangles(for: weights, in: canvas)

        #expect(rects.count == weights.count)
        #expect(!rectsOverlap(rects))
        let area = rects.reduce(0.0) { $0 + $1.width * $1.height }
        #expect(abs(area - canvas.width * canvas.height) < 0.01)

        let total = weights.reduce(0, +)
        let canvasArea = canvas.width * canvas.height
        for (weight, rect) in zip(weights, rects) {
            let expected = weight / total * canvasArea
            #expect(abs(rect.width * rect.height - expected) / canvasArea < 0.01)
        }
    }

    @Test("20 个等权重子项在 800×600 上最差长宽比不超过 3")
    func equalWeightsStayNearlySquare() {
        let canvas = CGRect(x: 0, y: 0, width: 800, height: 600)
        let rects = TreemapLayout.rectangles(for: Array(repeating: 1, count: 20), in: canvas)
        let worst = rects.map { max($0.width / $0.height, $0.height / $0.width) }.max() ?? 0
        #expect(worst <= 3)
    }

    @Test("放不下的子项合并为一个其他块")
    func tinyChildrenCollapseIntoOneBucket() {
        let tiny = (0..<50).map {
            DirectoryNode(name: "t\($0)", path: "/r/t\($0)", size: 1, children: [], isDirectory: false)
        }
        let big = DirectoryNode(name: "big", path: "/r/big", size: 1_000, children: [], isDirectory: false)
        let root = DirectoryNode(name: "r", path: "/r", size: 1_050, children: [big] + tiny)
        let layout = TreemapLayout.compute(
            root: root,
            in: CGRect(x: 0, y: 0, width: 100, height: 100),
            maxDepth: 0
        )
        #expect(layout.tiles.contains { $0.name == "big" && !$0.isAggregate })
        #expect(layout.tiles.filter(\.isAggregate).count == 1)
        #expect(layout.tiles.contains { $0.name == TreemapLayout.otherBucketName && $0.size == 50 })
        #expect(!layout.tiles.contains { $0.name == "t0" })
    }

    private func rectsOverlap(_ rects: [CGRect]) -> Bool {
        for left in 0..<rects.count {
            for right in (left + 1)..<rects.count {
                let hit = rects[left].intersection(rects[right])
                if hit.width > 0.01, hit.height > 0.01 { return true }
            }
        }
        return false
    }
}

@Suite("目录树删除后的大小")
struct DirectoryNodeRemovalTests {
    @Test("删除一个节点后所有祖先的大小相应减少")
    func removingANodeShrinksEveryAncestor() {
        let leaf = DirectoryNode(name: "leaf", path: "/root/a/leaf", size: 10, isDirectory: false)
        let sibling = DirectoryNode(name: "sib", path: "/root/a/sib", size: 30, isDirectory: false)
        let child = DirectoryNode(name: "a", path: "/root/a", size: 40, children: [leaf, sibling])
        let root = DirectoryNode(name: "root", path: "/root", size: 100, children: [child])

        let updated = root.removingDescendant(at: leaf.path)
        let updatedChild = updated.children[0]

        #expect(updated.size == 90)
        #expect(updatedChild.size == 30)
        #expect(updatedChild.children.map(\.path) == [sibling.path])
    }
}
