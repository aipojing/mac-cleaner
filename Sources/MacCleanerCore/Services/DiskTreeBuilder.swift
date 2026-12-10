import Foundation

public struct DiskTreeBuilder: Sendable {
    private let executor: FileTraversalExecutor

    public init() {
        self.executor = .shared
    }

    package init(executor: FileTraversalExecutor) {
        self.executor = executor
    }

    var usesSharedTraversalExecutor: Bool { executor === FileTraversalExecutor.shared }

    /// 用 fts 构建深度有限的目录树。
    /// 遍历在专用 worker 上执行：页面关闭取消任务后，许可等待立即抛
    /// CancellationError，运行中的遍历通过共享 token 在下一轮中止。
    /// 取消或失败时返回空根节点（调用方是正在关闭的页面，无需错误细节）。
    public func buildTree(at path: String, maxDepth: Int = 3) async -> DirectoryNode {
        do {
            return try await buildTreeFTS(at: path, maxDepth: maxDepth)
        } catch {
            return DirectoryNode(
                name: (path as NSString).lastPathComponent,
                path: path,
                size: 0,
                children: []
            )
        }
    }

    /// 单次 fts 遍历构建目录树：自底向上累计每个目录的 allocated size，
    /// 不再对每个子目录重复遍历其子树（旧实现是 O(深度) 次全树遍历）。
    /// 整个遍历只占用一个共享遍历执行器许可；可取消。
    private func buildTreeFTS(at rootPath: String, maxDepth: Int) async throws -> DirectoryNode {
        let skipNames: Set<String> = [".Trash", ".Spotlight-V100", ".fseventsd"]
        let rootName = (rootPath as NSString).lastPathComponent

        // 遍历结果：所有目录的完整大小 + maxDepth 范围内的直接子项记录
        struct TraversalResult {
            var dirSizes: [String: Int64] = [:]
            var childRecords: [String: [(name: String, path: String, isDir: Bool, size: Int64)]] = [:]
        }

        let traversal = try await executor.run { cancellation in
            var result = TraversalResult()

            let cPath = rootPath.withCString { strdup($0) }
            guard let cPath else { return result }
            defer { free(cPath) }

            var paths: [UnsafeMutablePointer<CChar>?] = [cPath, nil]
            guard let fts = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return result }
            defer { fts_close(fts) }

            // 帧按 fts_level 对齐：跳过的目录不压帧，它的 FTS_DP 对不上栈就忽略；
            // FTS_DNR 不会再有 FTS_DP，当时丢掉已经压入的帧。
            var frames = DirectoryFrames()
            var seenObjects: Set<String> = []
            let progress = ScanProgress.shared

            while let entry = fts_read(fts) {
                executor.didReadTraversalEntry(cancellation)
                try cancellation.checkCancellation()

                let info = entry.pointee.fts_info
                let path = String(cString: entry.pointee.fts_path)
                let level = Int(entry.pointee.fts_level)

                switch Int32(info) {
                case FTS_D:
                    let name = (path as NSString).lastPathComponent
                    if skipNames.contains(name) {
                        fts_set(fts, entry, FTS_SKIP)
                        continue
                    }
                    if level > 0 && level - 1 <= maxDepth {
                        let parent = (path as NSString).deletingLastPathComponent
                        result.childRecords[parent, default: []].append((name, path, true, 0))
                    }
                    frames.enter(path: path, level: level)

                case FTS_DP:
                    frames.leave(level: level)

                case FTS_F, FTS_SL, FTS_SLNONE:
                    let st = entry.pointee.fts_statp.pointee
                    // 同一 device/inode 的硬链接整棵树只计一次
                    let key = "\(st.st_dev):\(st.st_ino)"
                    let size = seenObjects.insert(key).inserted
                        ? max(0, Int64(st.st_blocks)) * 512
                        : 0
                    if size > 0 {
                        frames.addFile(bytes: size, level: level)
                    }
                    if level - 1 <= maxDepth {
                        let parent = (path as NSString).deletingLastPathComponent
                        let name = (path as NSString).lastPathComponent
                        result.childRecords[parent, default: []].append((name, path, false, size))
                    }
                    progress.report(path: path)

                case FTS_DNR:
                    frames.discardUnreadable(level: level)

                default:
                    continue
                }
            }
            result.dirSizes = frames.dirSizes
            return result
        }

        let dirSizes = traversal.dirSizes
        let childRecords = traversal.childRecords

        guard dirSizes[rootPath] != nil else {
            return DirectoryNode(name: rootName, path: rootPath, size: 0, children: [])
        }

        // 自底向上物化节点；大目录展开到 maxDepth，小目录保留为叶子
        func makeNode(path: String, name: String, depthLeft: Int) -> DirectoryNode {
            let records = childRecords[path] ?? []
            let children: [DirectoryNode] = records.map { rec in
                let dirSize = dirSizes[rec.path] ?? 0
                if rec.isDir && depthLeft > 1 && dirSize > 10 * 1024 * 1024 {
                    return makeNode(path: rec.path, name: rec.name, depthLeft: depthLeft - 1)
                }
                return DirectoryNode(
                    name: rec.name,
                    path: rec.path,
                    size: rec.isDir ? dirSize : rec.size,
                    children: [],
                    isDirectory: rec.isDir
                )
            }
            .sorted { $0.size > $1.size }

            return DirectoryNode(
                name: name,
                path: path,
                size: dirSizes[path] ?? children.reduce(Int64(0)) { $0 + $1.size },
                children: children
            )
        }

        return makeNode(path: rootPath, name: rootName, depthLeft: maxDepth)
    }
}

/// 目录大小帧栈。下标 i 是第 i 层目录。
/// 跳过的目录不压帧，因此它的 `FTS_DP` 因层数对不上而被忽略。
/// `FTS_DNR` 先压过帧且不会再有 `FTS_DP`，由 `discardUnreadable` 丢掉。
private struct DirectoryFrames {
    private struct Frame {
        let path: String
        var size: Int64
    }

    private var frames: [Frame] = []
    var dirSizes: [String: Int64] = [:]

    mutating func enter(path: String, level: Int) {
        discardFrames(deeperThan: level)
        frames.append(Frame(path: path, size: 0))
    }

    mutating func leave(level: Int) {
        guard frames.count == level + 1, let frame = frames.popLast() else { return }
        dirSizes[frame.path] = frame.size
        guard let parent = frames.indices.last else { return }
        frames[parent].size += frame.size
    }

    mutating func addFile(bytes: Int64, level: Int) {
        discardFrames(deeperThan: level)
        guard level > 0, frames.count == level else { return }
        frames[level - 1].size += bytes
    }

    mutating func discardUnreadable(level: Int) {
        discardFrames(deeperThan: level)
    }

    private mutating func discardFrames(deeperThan level: Int) {
        if frames.count > level {
            frames.removeLast(frames.count - level)
        }
    }
}
