import Foundation

public struct DiskScanner: Sendable {
    private let executor: FileTraversalExecutor

    /// 兼容现有测试入口；实际探针归统一的 FTSTraversalGate 所有。
    static var ftsConcurrencyTracker: FTSConcurrencyTracker {
        FTSTraversalGate.tracker
    }

    public init() {
        self.executor = .shared
    }

    package init(executor: FileTraversalExecutor) {
        self.executor = executor
    }

    var usesSharedTraversalExecutor: Bool { executor === FileTraversalExecutor.shared }

    /// 同步入口（遗留调用点）：遍历在专用 worker 上执行，但调用线程仍会
    /// 阻塞等待结果。async 代码请使用 `directorySizeAsync(at:)`（等待挂起、可取消）。
    public func directorySize(at path: String) -> Int64 {
        (try? executor.runBlocking { cancellation in
            try ftsDirectorySize(at: path, cancellation: cancellation)
        }) ?? 0
    }

    public func directorySize(at url: URL) -> Int64 {
        directorySize(at: url.path)
    }

    /// async 入口：许可等待挂起而非阻塞线程，等待中被取消立即生效（返回 0）。
    public func directorySizeAsync(at path: String) async -> Int64 {
        (try? await executor.run { cancellation in
            try self.ftsDirectorySize(at: path, cancellation: cancellation)
        }) ?? 0
    }

    /// async 入口：一次遍历 `path`，同时得到若干后代目录各自的大小。
    /// 后代目录的结果与单独调用 `directorySizeAsync(at:)` 一致（各自做硬链接去重）。
    package func directorySizesAsync(at path: String, including subtrees: Set<String>) async -> DirectorySubtreeSizes {
        (try? await executor.run { cancellation in
            try self.ftsMeasure(at: path, subtrees: subtrees, cancellation: cancellation)
        }) ?? DirectorySubtreeSizes(total: 0, subtrees: Dictionary(uniqueKeysWithValues: subtrees.map { ($0, 0) }))
    }

    private func ftsDirectorySize(
        at path: String,
        cancellation: TraversalCancellationToken
    ) throws -> Int64 {
        try ftsMeasure(at: path, subtrees: [], cancellation: cancellation).total
    }

    /// 使用 POSIX fts 快速计算目录实际占用（st_blocks * 512，比 FileManager.enumerator 快 5-10 倍）。
    /// 同一 device/inode 的硬链接只计一次；符号链接只统计链接对象自身，不跟随目标。
    /// 许可由调用方（sync/async 入口）持有，此处只负责遍历。
    ///
    /// 热路径：文件条目不构造路径字符串；硬链接去重只对 `st_nlink > 1` 的对象查集合；
    /// 进度按目录上报。
    private func ftsMeasure(
        at path: String,
        subtrees: Set<String>,
        cancellation: TraversalCancellationToken
    ) throws -> DirectorySubtreeSizes {
        var tracker = SubtreeSizeTracker(paths: subtrees)
        let cPath = path.withCString { strdup($0) }
        guard let cPath else { return DirectorySubtreeSizes(total: 0, subtrees: tracker.sizes()) }
        defer { free(cPath) }

        var paths: [UnsafeMutablePointer<CChar>?] = [cPath, nil]
        guard let fts = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR, nil) else {
            return DirectorySubtreeSizes(total: 0, subtrees: tracker.sizes())
        }
        defer { fts_close(fts) }

        let progress = ScanProgress.shared
        var totalSize: Int64 = 0
        var ledger = HardLinkLedger()
        while let entry = fts_read(fts) {
            executor.didReadTraversalEntry(cancellation)
            try cancellation.checkCancellation()
            switch Int32(entry.pointee.fts_info) {
            case FTS_D:
                progress.report(pathPointer: entry.pointee.fts_path)
                tracker.enterDirectory(entry)
            case FTS_DP, FTS_DNR:
                tracker.leaveDirectory(entry)
            case FTS_F, FTS_SL, FTS_SLNONE:
                let st = entry.pointee.fts_statp.pointee
                totalSize += ledger.countedBytes(st)
                tracker.addObject(st)
            default:
                continue
            }
        }
        return DirectorySubtreeSizes(total: totalSize, subtrees: tracker.sizes())
    }

    /// 并发计算多个目录的大小。许可等待挂起（不阻塞协作线程），可取消。
    public func directorySizes(at paths: [String]) async -> [String: Int64] {
        await withTaskGroup(of: (String, Int64).self) { group in
            for path in paths {
                group.addTask {
                    (path, await self.directorySizeAsync(at: path))
                }
            }
            var results: [String: Int64] = [:]
            for await (path, size) in group {
                results[path] = size
            }
            return results
        }
    }

    /// 同步批量计算多个目录大小。整个 batch 只提交一个专用 worker job，
    /// job 内顺序遍历路径；遗留同步调用方会阻塞等待该 job 完成。
    public func directorySizesBatch(paths: [String]) -> [String: Int64] {
        guard !paths.isEmpty else { return [:] }
        return (try? executor.runBlocking { cancellation in
            var results: [String: Int64] = [:]
            results.reserveCapacity(paths.count)
            for path in paths {
                try cancellation.checkCancellation()
                results[path] = try ftsDirectorySize(at: path, cancellation: cancellation)
            }
            return results
        }) ?? [:]
    }

    public func directoryExists(at path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    public func fileExists(at path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    public func subdirectories(at path: String) -> [String] {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(atPath: path) else {
            return []
        }
        return contents.compactMap { name in
            let fullPath = (path as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: fullPath, isDirectory: &isDir), isDir.boolValue else {
                return nil
            }
            return fullPath
        }.sorted()
    }

    public func largeFiles(under path: String, minSize: Int64 = 100 * 1024 * 1024, limit: Int = 50) -> [(path: String, size: Int64)] {
        (try? executor.runBlocking { cancellation in
            let cPath = path.withCString { strdup($0) }
            guard let cPath else { return [] }
            defer { free(cPath) }

            // 与大文件模块共用排除集合：.git/node_modules/Pods 等目录
            // 内容删除即损坏仓库或工程，不能作为普通大文件候选。
            let skipDirs: Set<String> = ScanTraversalExclusions.common.union(["Library", ".Trash"])

            var paths: [UnsafeMutablePointer<CChar>?] = [cPath, nil]
            guard let fts = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR, nil) else {
                return []
            }
            defer { fts_close(fts) }

            var results: [(path: String, size: Int64)] = []

            while let entry = fts_read(fts) {
                executor.didReadTraversalEntry(cancellation)
                try cancellation.checkCancellation()
                let filePath = String(cString: entry.pointee.fts_path)
                let name = (filePath as NSString).lastPathComponent

                // 跳过指定目录与已识别的项目构建产物目录
                if entry.pointee.fts_info == FTS_D
                    && (skipDirs.contains(name) || ScanTraversalExclusions.isProjectArtifact(path: filePath, name: name)) {
                    fts_set(fts, entry, FTS_SKIP)
                    continue
                }

                if entry.pointee.fts_info == FTS_F {
                    let fileSize = Int64(entry.pointee.fts_statp.pointee.st_size)
                    if fileSize >= minSize {
                        results.append((path: filePath, size: fileSize))
                    }
                }
            }

            return results
                .sorted { $0.size > $1.size }
                .prefix(limit)
                .map { $0 }
        }) ?? []
    }

    public static let homeDirectory: String = {
        if let pw = getpwuid(getuid()) {
            return String(cString: pw.pointee.pw_dir)
        }
        return NSHomeDirectory()
    }()
}
