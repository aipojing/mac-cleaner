import Foundation
import CoreGraphics

public struct TreemapTile: Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let path: String
    public let size: Int64
    public let rect: CGRect
    public let depth: Int
    public let colorIndex: Int
    public let isDirectory: Bool
    /// 面积过小、被合并进「其他」的块。没有真实路径，不能打开或删除。
    public let isAggregate: Bool

    public init(node: DirectoryNode, rect: CGRect, depth: Int, colorIndex: Int, isAggregate: Bool = false) {
        self.id = node.id
        self.name = node.name
        self.path = node.path
        self.size = node.size
        self.rect = rect
        self.depth = depth
        self.colorIndex = colorIndex
        self.isDirectory = node.isDirectory
        self.isAggregate = isAggregate
    }
}

public struct TreemapLayout: Sendable {
    public static let otherBucketName = "其他"
    public let tiles: [TreemapTile]

    /// 按权重把矩形切满。返回顺序与 `weights` 相同。
    public static func rectangles(for weights: [Double], in rect: CGRect) -> [CGRect] {
        var output = Array(repeating: CGRect.zero, count: weights.count)
        let positive = weights.enumerated().filter { $0.element > 0 }
        let total = positive.reduce(0.0) { $0 + $1.element }
        guard total > 0, rect.width > 0, rect.height > 0 else { return output }

        let canvas = Double(rect.width * rect.height)
        var areas = Array(repeating: 0.0, count: weights.count)
        for item in positive {
            areas[item.offset] = item.element / total * canvas
        }
        let order = positive.sorted { $0.element > $1.element }.map(\.offset)
        place(order: order, areas: areas, in: rect, output: &output)
        return output
    }

    /// Squarified treemap 算法
    public static func compute(root: DirectoryNode, in rect: CGRect, maxDepth: Int = 2) -> TreemapLayout {
        var tiles: [TreemapTile] = []
        layoutChildren(
            children: root.children,
            rect: rect,
            parentSize: root.size,
            depth: 0,
            maxDepth: maxDepth,
            colorIndex: 0,
            tiles: &tiles
        )
        return TreemapLayout(tiles: tiles)
    }

    private static func layoutChildren(
        children: [DirectoryNode],
        rect: CGRect,
        parentSize: Int64,
        depth: Int,
        maxDepth: Int,
        colorIndex: Int,
        tiles: inout [TreemapTile]
    ) {
        guard parentSize > 0, !children.isEmpty, rect.width > 1, rect.height > 1 else { return }

        let display = displayChildren(children, in: rect)
        let rects = rectangles(for: display.map { Double($0.size) }, in: rect)

        for (index, child) in display.enumerated() {
            guard index < rects.count else { break }
            let childRect = rects[index]
            guard childRect.width > 2, childRect.height > 2 else { continue }

            let aggregate = child.path.isEmpty && child.name == otherBucketName
            let ci = depth == 0 ? index : colorIndex
            tiles.append(TreemapTile(
                node: child,
                rect: childRect,
                depth: depth,
                colorIndex: ci,
                isAggregate: aggregate
            ))

            if !aggregate, depth < maxDepth, child.isDirectory, !child.children.isEmpty {
                layoutInset(child, rect: childRect, depth: depth, maxDepth: maxDepth, colorIndex: ci, tiles: &tiles)
            }
        }
    }

    private static func layoutInset(
        _ child: DirectoryNode,
        rect: CGRect,
        depth: Int,
        maxDepth: Int,
        colorIndex: Int,
        tiles: inout [TreemapTile]
    ) {
        let inset = rect.insetBy(dx: 1, dy: 1)
        guard inset.width > 4, inset.height > 4 else { return }
        layoutChildren(
            children: child.children,
            rect: inset,
            parentSize: child.size,
            depth: depth + 1,
            maxDepth: maxDepth,
            colorIndex: colorIndex,
            tiles: &tiles
        )
    }

    /// 应占面积放不下一个 2×2 块的子项合成一个「其他」。
    private static func displayChildren(_ children: [DirectoryNode], in rect: CGRect) -> [DirectoryNode] {
        let canvas = Double(rect.width * rect.height)
        let total = children.reduce(Int64(0)) { $0 + max($1.size, 0) }
        guard total > 0, canvas > 0 else { return [] }
        // 沿短边铺开时厚度达不到 2 点的子项，单独画出来只是一条缝。
        let minimumArea = 2 * min(Double(rect.width), Double(rect.height))
        var visible: [DirectoryNode] = []
        var hidden: [DirectoryNode] = []
        for child in children.sorted(by: { $0.size > $1.size }) {
            let share = Double(max(child.size, 0)) / Double(total) * canvas
            if share > minimumArea {
                visible.append(child)
            } else {
                hidden.append(child)
            }
        }
        guard !hidden.isEmpty else { return visible }
        let bucket = DirectoryNode(
            name: otherBucketName,
            path: "",
            size: hidden.reduce(0) { $0 + max($1.size, 0) },
            children: hidden,
            isDirectory: false
        )
        guard bucket.size > 0 else { return visible }
        return visible + [bucket]
    }

    private static func place(order: [Int], areas: [Double], in rect: CGRect, output: inout [CGRect]) {
        guard !order.isEmpty, rect.width > 0, rect.height > 0 else { return }
        if order.count == 1 {
            output[order[0]] = rect
            return
        }
        let side = min(Double(rect.width), Double(rect.height))
        var row: [Int] = []
        var cursor = 0
        while cursor < order.count {
            let candidate = row + [order[cursor]]
            if row.isEmpty || worst(candidate, areas: areas, side: side) <= worst(row, areas: areas, side: side) {
                row.append(order[cursor])
                cursor += 1
            } else {
                break
            }
        }
        let leftover = placeRow(row, areas: areas, in: rect, fillsRemainder: cursor == order.count, output: &output)
        place(order: Array(order[cursor...]), areas: areas, in: leftover, output: &output)
    }

    private static func worst(_ row: [Int], areas: [Double], side: Double) -> Double {
        let values = row.map { areas[$0] }
        let sum = values.reduce(0, +)
        guard let largest = values.max(), let smallest = values.min(),
              sum > 0, side > 0, smallest > 0 else {
            return .greatestFiniteMagnitude
        }
        let sideSquared = side * side
        let sumSquared = sum * sum
        return max(sideSquared * largest / sumSquared, sumSquared / (sideSquared * smallest))
    }

    private static func placeRow(
        _ row: [Int],
        areas: [Double],
        in rect: CGRect,
        fillsRemainder: Bool,
        output: inout [CGRect]
    ) -> CGRect {
        let sum = row.reduce(0.0) { $0 + areas[$1] }
        if rect.width >= rect.height {
            return placeColumn(row, areas: areas, sum: sum, in: rect, fillsRemainder: fillsRemainder, output: &output)
        }
        return placeStrip(row, areas: areas, sum: sum, in: rect, fillsRemainder: fillsRemainder, output: &output)
    }

    private static func placeColumn(
        _ row: [Int],
        areas: [Double],
        sum: Double,
        in rect: CGRect,
        fillsRemainder: Bool,
        output: inout [CGRect]
    ) -> CGRect {
        let rowWidth = fillsRemainder ? Double(rect.width) : sum / Double(rect.height)
        var y = Double(rect.minY)
        for (offset, index) in row.enumerated() {
            let height = offset == row.count - 1 ? Double(rect.maxY) - y : areas[index] / rowWidth
            output[index] = CGRect(x: Double(rect.minX), y: y, width: rowWidth, height: height)
            y += height
        }
        return CGRect(
            x: Double(rect.minX) + rowWidth,
            y: Double(rect.minY),
            width: Double(rect.maxX) - (Double(rect.minX) + rowWidth),
            height: Double(rect.height)
        )
    }

    private static func placeStrip(
        _ row: [Int],
        areas: [Double],
        sum: Double,
        in rect: CGRect,
        fillsRemainder: Bool,
        output: inout [CGRect]
    ) -> CGRect {
        let rowHeight = fillsRemainder ? Double(rect.height) : sum / Double(rect.width)
        var x = Double(rect.minX)
        for (offset, index) in row.enumerated() {
            let width = offset == row.count - 1 ? Double(rect.maxX) - x : areas[index] / rowHeight
            output[index] = CGRect(x: x, y: Double(rect.minY), width: width, height: rowHeight)
            x += width
        }
        return CGRect(
            x: Double(rect.minX),
            y: Double(rect.minY) + rowHeight,
            width: Double(rect.width),
            height: Double(rect.maxY) - (Double(rect.minY) + rowHeight)
        )
    }
}
