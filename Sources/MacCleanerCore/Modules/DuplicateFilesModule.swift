import Darwin
import Foundation

/// 重复文件扫描的抽样与全量哈希。测试可注入计数实现。
package protocol DuplicateContentHashing: Sendable {
    func sampledHash(path: String, logicalSize: Int64, chunkSize: Int64) -> String?
    func computeFullHash(at path: String) async throws -> String
}

extension FileHasher: DuplicateContentHashing {}

/// 测试用的一次 lstat 结果。生产扫描不构造它，fts 直接把 `stat` 交给记录函数。
package struct DuplicateFileSnapshot: Sendable {
    let path: String
    let flags: UInt32
    let device: UInt64
    let inode: UInt64
    let mode: mode_t
    let logicalSize: Int64
    let blocks: Int64
    let linkCount: UInt64
    let modificationTimeNanoseconds: Int64

    func statValue() -> stat {
        var fileStat = stat()
        fileStat.st_flags = flags
        fileStat.st_dev = dev_t(Int32(device))
        fileStat.st_ino = ino_t(inode)
        fileStat.st_mode = mode
        fileStat.st_size = off_t(logicalSize)
        fileStat.st_blocks = blkcnt_t(blocks)
        fileStat.st_nlink = nlink_t(linkCount)
        let seconds = modificationTimeNanoseconds / 1_000_000_000
        let nanos = modificationTimeNanoseconds % 1_000_000_000
        fileStat.st_mtimespec = timespec(tv_sec: time_t(seconds), tv_nsec: Int(nanos))
        return fileStat
    }
}

public struct DuplicateFilesModule: CleanerModule, Sendable {
    public let identifier = ModuleIdentifier.duplicateFiles
    public let displayName = "重复文件"
    public let description = "相同内容的重复文件"

    /// 不超过这个大小时，抽样已经读完整个文件，结果就是全量哈希。
    static let sampleChunkSize: Int64 = 65_536

    public let scanRoot: String
    public let minSize: Int64
    /// 扫描各阶段的展示名。界面用来显示进度。
    public var stageReporter: (@Sendable (String) -> Void)?
    private let hasher: any DuplicateContentHashing
    private let skipDirectories: Set<String>
    private let identityProvider: any FileIdentityProviding
    private let hashCache: FileHashCache?
    private let deleter: Deleter
    private let traversalExecutor: FileTraversalExecutor
    /// 测试注入的枚举结果。生产扫描为 nil，走 fts。
    /// 本机不能给普通临时文件设置 `SF_DATALESS`，测试用构造出的 stat 走同一条记录函数。
    private let fileSnapshots: [DuplicateFileSnapshot]?
    /// 最近一次扫描的组记录，供 clean 做执行层不变量与漂移校验。
    private let scanRegistry = DuplicateScanRegistry()

    /// 默认跳过的目录：与所有递归扫描共用 ScanTraversalExclusions，
    /// 另加构建产物与虚拟环境目录。
    public static let defaultSkipDirectories: Set<String> =
        ScanTraversalExclusions.common.union([
            "Library", ".Trash",
            ".build", "DerivedData",
            "venv", ".venv", "__pycache__", ".tox",
        ])

    public init(
        scanRoot: String = DiskScanner.homeDirectory,
        minSize: Int64 = 1024,
        hasher: FileHasher = FileHasher(),
        skipDirectories: Set<String>? = nil,
        identityProvider: any FileIdentityProviding = POSIXFileIdentityProvider(),
        hashCache: FileHashCache? = nil,
        deleter: Deleter = Deleter()
    ) {
        self.init(
            scanRoot: scanRoot,
            minSize: minSize,
            hasher: hasher,
            skipDirectories: skipDirectories,
            identityProvider: identityProvider,
            hashCache: hashCache,
            deleter: deleter,
            traversalExecutor: .shared,
            fileSnapshots: nil
        )
    }

    package init(
        scanRoot: String = DiskScanner.homeDirectory,
        minSize: Int64 = 1024,
        hasher: any DuplicateContentHashing = FileHasher(),
        skipDirectories: Set<String>? = nil,
        identityProvider: any FileIdentityProviding = POSIXFileIdentityProvider(),
        hashCache: FileHashCache? = nil,
        deleter: Deleter = Deleter(),
        traversalExecutor: FileTraversalExecutor,
        fileSnapshots: [DuplicateFileSnapshot]? = nil
    ) {
        self.scanRoot = scanRoot
        self.minSize = minSize
        self.hasher = hasher
        self.skipDirectories = skipDirectories ?? Self.defaultSkipDirectories
        self.identityProvider = identityProvider
        self.hashCache = hashCache
        self.deleter = deleter
        self.traversalExecutor = traversalExecutor
        self.fileSnapshots = fileSnapshots
        self.stageReporter = nil
    }

    public static let groupingStage = "按文件大小筛选"
    public static let samplingStage = "计算部分哈希"
    public static let confirmingStage = "计算完整哈希"

    var usesSharedTraversalExecutor: Bool {
        traversalExecutor === FileTraversalExecutor.shared
    }

    public func isAvailable() -> Bool { true }

    /// 同一物理对象（device + inode）：多个硬链接路径共享内容，
    /// hash 只计算一次，但每条路径都独立成为候选。
    struct PhysicalObject: Sendable {
        let metadata: FileMetadata
        var paths: [String]
    }

    /// full hash 确认的重复组：id 为 full SHA-256；每个对象携带扫描时的
    /// sampled hash，供 clean 前的内容漂移重验比对。
    struct ConfirmedGroup: Sendable {
        let id: String
        let objects: [(object: PhysicalObject, sampledHash: String)]
    }

    public func scan(context: ScanContext) async throws -> ScanResult {
        let start = Date()
        stageReporter?(Self.groupingStage)

        // Phase 1: fts 枚举，按逻辑大小分桶（内容相同必然大小相同）。
        // 占用一个文件任务许可，枚举与元数据来自同一次 lstat。
        // SF_DATALESS 文件在这里被排除，不会进入后续抽样或全量哈希。
        let grouping = try await context.fileTaskLimiter.withPermit {
            try await self.groupFilesBySize()
        }

        // Phase 2: 同大小桶内按 (device,inode) 合并物理对象；
        // 同 inode 硬链接不形成重复组（组必须包含 ≥2 个不同 inode）。
        let buckets = Self.physicalObjectBuckets(from: grouping.groups)

        // Phase 3: 首/中/尾三段抽样（最多各 64 KiB），hash 并发受限
        stageReporter?(Self.samplingStage)
        let sampledGroups = try await refineBySampledHash(buckets: buckets, context: context)

        // Phase 4: 只对 sampled hash 相同的桶计算 full hash（持久化缓存）
        stageReporter?(Self.confirmingStage)
        let confirmedGroups = try await confirmByFullHash(sampledGroups: sampledGroups, context: context)

        // 取消时 hash 阶段传播 CancellationError；此处兜底
        try Task.checkCancellation()

        // 转换为 CleanableItem：身份与 linkCount 来自枚举时的同一次 lstat。
        // 硬链接的每条路径独立成为候选（不隐式合并删除）。
        var items: [CleanableItem] = []
        for group in confirmedGroups {
            for entry in group.objects {
                let metadata = entry.object.metadata
                for path in entry.object.paths {
                    items.append(CleanableItem(
                        path: path,
                        displayName: (path as NSString).lastPathComponent,
                        size: metadata.allocatedSize,
                        category: .duplicateFiles,
                        subcategory: group.id,
                        evidenceTags: ["duplicate-file", "content-hash"],
                        fileIdentity: metadata.identity,
                        allocatedSize: metadata.allocatedSize,
                        linkCount: metadata.linkCount,
                        lastActivityDate: Self.date(fromNanoseconds: metadata.modificationTimeNanoseconds)
                    ))
                }
            }
        }

        // 记录执行层校验所需的组成员与抽样指纹
        // （clean 的“每组至少保留一份”不变量与删除前漂移重验）。
        var memberMap: [String: Set<String>] = [:]
        var recordMap: [String: DuplicateScanRegistry.FileRecord] = [:]
        for group in confirmedGroups {
            for entry in group.objects {
                for path in entry.object.paths {
                    memberMap[group.id, default: []].insert(path)
                    recordMap[path] = DuplicateScanRegistry.FileRecord(
                        groupHash: group.id,
                        logicalSize: entry.object.metadata.logicalSize,
                        sampledHash: entry.sampledHash
                    )
                }
            }
        }
        await scanRegistry.replace(groupMembers: memberMap, fileRecords: recordMap)

        return ScanResult(
            module: .duplicateFiles,
            items: items,
            scanDuration: Date().timeIntervalSince(start),
            issues: Self.datalessIssues(count: grouping.datalessFileCount, root: scanRoot)
        )
    }

    /// 执行层防护（不依赖 UI 层的 keptFiles 选择）：
    /// 1. 组保留不变量：按 subcategory（组 hash）分组，某组的所有已知路径
    ///    都在删除列表中时整组拒绝删除。组的已知成员来自本模块最近一次扫描；
    ///    无扫描记录时按“传入 items 构成完整一组”处理（同组 ≥2 条即拒绝，
    ///    单条目无法证明属于重复组则放行）。
    /// 2. 内容漂移重验：扫描记录在案的路径，删除前重新计算 sampled hash，
    ///    与扫描时不一致（扫描后内容已变，可能不再是重复）则拒绝该文件。
    public func clean(items: [CleanableItem], dryRun: Bool) async throws -> CleanupReport {
        let groupMembers = await scanRegistry.groupMembers
        let fileRecords = await scanRegistry.fileRecords

        var rejectedGroups: Set<String> = []
        for (hash, groupItems) in Dictionary(grouping: items, by: { $0.subcategory ?? "" }) {
            guard !hash.isEmpty else { continue }
            if let known = groupMembers[hash] {
                if known.isSubset(of: Set(groupItems.map(\.path))) {
                    rejectedGroups.insert(hash)
                }
            } else if groupItems.count >= 2 {
                rejectedGroups.insert(hash)
            }
        }

        var allowed: [CleanableItem] = []
        var rejected: [FailedItem] = []
        for item in items {
            if rejectedGroups.contains(item.subcategory ?? "") {
                rejected.append(FailedItem(
                    path: item.path,
                    error: "整组删除会破坏“每组至少保留一份”不变量，已拒绝",
                    reason: .unsafeTarget,
                    expectedSize: item.size
                ))
                continue
            }
            if let record = fileRecords[item.path] {
                let current = hasher.sampledHash(
                    path: item.path,
                    logicalSize: record.logicalSize,
                    chunkSize: Self.sampleChunkSize
                )
                if current != record.sampledHash {
                    rejected.append(FailedItem(
                        path: item.path,
                        error: "扫描后文件内容已变化，可能不再是重复文件，已拒绝",
                        reason: .contentModified,
                        expectedSize: item.size
                    ))
                    continue
                }
            }
            allowed.append(item)
        }

        let report = deleter.delete(items: allowed, module: .duplicateFiles, dryRun: dryRun, useTrash: true)
        if !dryRun {
            // 已删路径移出组记录：组内只剩一份时后续删除会被不变量拦截
            await scanRegistry.removePaths(report.deletedItems.map(\.path))
        }
        return CleanupReport(
            module: .duplicateFiles,
            deletedItems: report.deletedItems,
            failedItems: report.failedItems + rejected,
            dryRun: dryRun
        )
    }

    /// 从 ScanResult 重建 DuplicateGroup 列表。修改时间只用扫描时带出的
    /// `lastActivityDate`，不再读取文件系统；缺失时保持 nil。
    public func groups(from result: ScanResult) -> [DuplicateGroup] {
        var grouped: [String: [DuplicateFile]] = [:]

        for item in result.items {
            let hash = item.subcategory ?? ""
            let file = DuplicateFile(
                path: item.path,
                size: item.size,
                modifiedDate: item.lastActivityDate,
                fileIdentity: item.fileIdentity
            )
            grouped[hash, default: []].append(file)
        }

        return grouped.compactMap { hash, files in
            guard files.count >= 2 else { return nil }
            return DuplicateGroup(id: hash, fileSize: files[0].size, files: files)
        }.sorted { $0.totalWastedSpace > $1.totalWastedSpace }
    }

    // MARK: - Phase 1: 大小分桶

    private struct SizeGrouping: Sendable {
        var groups: [Int64: [FileMetadata]] = [:]
        var datalessFileCount: Int = 0
    }

    /// 某个大小的第一个文件只留紧凑字段。出现第二个同大小文件时才建成完整元数据。
    private struct SizeAccumulator {
        private struct CompactFile {
            let path: String
            let device: UInt64
            let inode: UInt64
            let mode: mode_t
            let logicalSize: Int64
            let blocks: Int64
            let linkCount: UInt64
            let modificationTimeNanoseconds: Int64

            func metadata() -> FileMetadata {
                FileMetadata.fromStat(
                    path: path,
                    device: device,
                    inode: inode,
                    mode: mode,
                    logicalSize: logicalSize,
                    blocks: blocks,
                    linkCount: linkCount,
                    modificationTimeNanoseconds: modificationTimeNanoseconds
                )
            }
        }

        private final class FileList {
            var files: [FileMetadata]
            init(_ files: [FileMetadata]) { self.files = files }
        }

        private enum Slot {
            case only(CompactFile)
            case several(FileList)
        }

        private var slots: [Int64: Slot] = [:]
        var datalessFileCount = 0

        mutating func record(_ fileStat: stat, path: String, minSize: Int64) {
            guard DuplicateFilesModule.participatesInComparison(fileStat) else {
                datalessFileCount += 1
                return
            }
            let size = Int64(fileStat.st_size)
            guard size >= minSize else { return }
            let compact = CompactFile(
                path: path,
                device: UInt64(fileStat.st_dev),
                inode: UInt64(fileStat.st_ino),
                mode: fileStat.st_mode,
                logicalSize: size,
                blocks: Int64(fileStat.st_blocks),
                linkCount: UInt64(fileStat.st_nlink),
                modificationTimeNanoseconds: Int64(fileStat.st_mtimespec.tv_sec) * 1_000_000_000
                    + Int64(fileStat.st_mtimespec.tv_nsec)
            )
            switch slots[size] {
            case nil:
                slots[size] = .only(compact)
            case .only(let first):
                slots[size] = .several(FileList([first.metadata(), compact.metadata()]))
            case .several(let list):
                list.files.append(compact.metadata())
            }
        }

        func grouping() -> SizeGrouping {
            var groups: [Int64: [FileMetadata]] = [:]
            for (size, slot) in slots {
                if case .several(let list) = slot, list.files.count >= 2 {
                    groups[size] = list.files
                }
            }
            return SizeGrouping(groups: groups, datalessFileCount: datalessFileCount)
        }
    }

    private static func date(fromNanoseconds nanos: Int64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(nanos) / 1_000_000_000)
    }

    /// 未下载到本机的 iCloud 文件（`SF_DATALESS`）不参与大小分桶，因此也不会被读取。
    static func participatesInComparison(_ fileStat: stat) -> Bool {
        fileStat.st_flags & UInt32(SF_DATALESS) == 0
    }

    private static func grouping(of snapshots: [DuplicateFileSnapshot], minSize: Int64) -> SizeGrouping {
        var accumulator = SizeAccumulator()
        for snapshot in snapshots {
            accumulator.record(snapshot.statValue(), path: snapshot.path, minSize: minSize)
        }
        return accumulator.grouping()
    }

    private static func datalessIssues(count: Int, root: String) -> [ScanIssue] {
        guard count > 0 else { return [] }
        return [ScanIssue(
            path: root,
            reason: .dataless,
            message: "\(count) 个未下载到本机的 iCloud 文件未参与比较"
        )]
    }

    private func groupFilesBySize() async throws -> SizeGrouping {
        if let fileSnapshots {
            return Self.grouping(of: fileSnapshots, minSize: minSize)
        }
        let minimumSize = minSize
        return try await traversalExecutor.run { cancellation in
            let cPath = scanRoot.withCString { strdup($0) }
            guard let cPath else { return SizeGrouping() }
            defer { free(cPath) }

            let skipDirs = self.skipDirectories

            var paths: [UnsafeMutablePointer<CChar>?] = [cPath, nil]
            guard let fts = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else {
                return SizeGrouping()
            }
            defer { fts_close(fts) }

            var accumulator = SizeAccumulator()

            while let entry = fts_read(fts) {
                traversalExecutor.didReadTraversalEntry(cancellation)
                try cancellation.checkCancellation()

                if entry.pointee.fts_info == FTS_D {
                    let dirPath = String(cString: entry.pointee.fts_path)
                    let dirName = (dirPath as NSString).lastPathComponent
                    if ScanTraversalExclusions.skipsDirectory(
                        name: dirName,
                        level: Int(entry.pointee.fts_level),
                        names: skipDirs
                    ) {
                        fts_set(fts, entry, FTS_SKIP)
                        continue
                    }
                }

                if entry.pointee.fts_info == FTS_F {
                    let filePath = String(cString: entry.pointee.fts_path)
                    accumulator.record(
                        entry.pointee.fts_statp.pointee,
                        path: filePath,
                        minSize: minimumSize
                    )
                }
            }

            return accumulator.grouping()
        }
    }

    // MARK: - Phase 2: 物理对象合并

    /// 同大小桶内按 (device,inode) 合并硬链接为物理对象；
    /// 只保留含 ≥2 个不同物理对象的桶。
    static func physicalObjectBuckets(
        from sizeGroups: [Int64: [FileMetadata]]
    ) -> [(size: Int64, objects: [PhysicalObject])] {
        var buckets: [(size: Int64, objects: [PhysicalObject])] = []

        for (size, metadatas) in sizeGroups.sorted(by: { $0.key < $1.key }) {
            var byInode: [String: PhysicalObject] = [:]
            var order: [String] = []
            for metadata in metadatas {
                let key = "\(metadata.identity.device):\(metadata.identity.inode)"
                if byInode[key] == nil {
                    byInode[key] = PhysicalObject(metadata: metadata, paths: [metadata.path])
                    order.append(key)
                } else {
                    byInode[key]?.paths.append(metadata.path)
                }
            }
            let objects = order.compactMap { byInode[$0] }
            if objects.count >= 2 {
                buckets.append((size, objects))
            }
        }

        return buckets
    }

    // MARK: - Phase 3: 三段抽样

    private struct HashWork: Sendable {
        let order: Int
        let size: Int64
        let object: PhysicalObject
    }

    private func refineBySampledHash(
        buckets: [(size: Int64, objects: [PhysicalObject])],
        context: ScanContext
    ) async throws -> [(size: Int64, sampled: [(object: PhysicalObject, hash: String)])] {
        let sampled = try await sampleAll(buckets: buckets, limiter: context.hashTaskLimiter)
        try Task.checkCancellation()
        return Self.groupSampled(sampled)
    }

    /// 一次许可里连续抽样的文件数。小文件的打开开销大于哈希本身，按文件申请许可会把时间花在调度上。
    private static let sampleBatchSize = 128

    /// 所有桶的对象进同一个任务组，完成后再按原顺序归组。
    private func sampleAll(
        buckets: [(size: Int64, objects: [PhysicalObject])],
        limiter: AsyncLimiter
    ) async throws -> [(order: Int, size: Int64, object: PhysicalObject, hash: String)] {
        let jobs = Self.hashWork(from: buckets)
        let hasher = self.hasher
        let chunkSize = Self.sampleChunkSize
        let batches = Self.slices(of: jobs, size: Self.sampleBatchSize)
        return try await withThrowingTaskGroup(
            of: [(Int, Int64, PhysicalObject, String)].self
        ) { group in
            for batch in batches {
                group.addTask {
                    try await Self.sampleBatch(batch, hasher: hasher, limiter: limiter, chunkSize: chunkSize)
                }
            }
            var collected: [(Int, Int64, PhysicalObject, String)] = []
            for try await found in group {
                collected.append(contentsOf: found)
            }
            collected.sort { $0.0 < $1.0 }
            return collected.map { (order: $0.0, size: $0.1, object: $0.2, hash: $0.3) }
        }
    }

    private static func hashWork(
        from buckets: [(size: Int64, objects: [PhysicalObject])]
    ) -> [HashWork] {
        var jobs: [HashWork] = []
        var order = 0
        for bucket in buckets {
            for object in bucket.objects {
                jobs.append(HashWork(order: order, size: bucket.size, object: object))
                order += 1
            }
        }
        return jobs
    }

    private static func slices<T>(of items: [T], size: Int) -> [[T]] {
        guard !items.isEmpty else { return [] }
        let step = max(1, size)
        var result: [[T]] = []
        var start = items.startIndex
        while start < items.endIndex {
            let end = items.index(start, offsetBy: step, limitedBy: items.endIndex) ?? items.endIndex
            result.append(Array(items[start..<end]))
            start = end
        }
        return result
    }

    private static func sampleBatch(
        _ jobs: [HashWork],
        hasher: any DuplicateContentHashing,
        limiter: AsyncLimiter,
        chunkSize: Int64
    ) async throws -> [(Int, Int64, PhysicalObject, String)] {
        try await limiter.withPermit {
            var found: [(Int, Int64, PhysicalObject, String)] = []
            found.reserveCapacity(jobs.count)
            for job in jobs {
                try Task.checkCancellation()
                guard let hash = hasher.sampledHash(
                    path: job.object.metadata.path,
                    logicalSize: job.object.metadata.logicalSize,
                    chunkSize: chunkSize
                ) else { continue }
                found.append((job.order, job.size, job.object, hash))
            }
            return found
        }
    }

    private static func groupSampled(
        _ sampled: [(order: Int, size: Int64, object: PhysicalObject, hash: String)]
    ) -> [(size: Int64, sampled: [(object: PhysicalObject, hash: String)])] {
        var result: [(size: Int64, sampled: [(object: PhysicalObject, hash: String)])] = []
        var index = 0
        while index < sampled.count {
            let size = sampled[index].size
            var batch: [(object: PhysicalObject, hash: String)] = []
            while index < sampled.count, sampled[index].size == size {
                batch.append((sampled[index].object, sampled[index].hash))
                index += 1
            }
            result.append(contentsOf: sampledGroups(size: size, batch: batch))
        }
        return result
    }

    private static func sampledGroups(
        size: Int64,
        batch: [(object: PhysicalObject, hash: String)]
    ) -> [(size: Int64, sampled: [(object: PhysicalObject, hash: String)])] {
        var byHash: [String: [(object: PhysicalObject, hash: String)]] = [:]
        var hashOrder: [String] = []
        for entry in batch {
            if byHash[entry.hash] == nil { hashOrder.append(entry.hash) }
            byHash[entry.hash, default: []].append(entry)
        }
        return hashOrder.compactMap { hash in
            guard let group = byHash[hash], group.count >= 2 else { return nil }
            return (size, group)
        }
    }

    // MARK: - Phase 4: full hash 确认（持久化缓存）

    private struct ConfirmedPiece: Sendable {
        let order: Int
        let object: PhysicalObject
        let sampledHash: String
        let fullHash: String
    }

    private func confirmByFullHash(
        sampledGroups: [(size: Int64, sampled: [(object: PhysicalObject, hash: String)])],
        context: ScanContext
    ) async throws -> [ConfirmedGroup] {
        let outcome = try await confirmPieces(
            sampledGroups: sampledGroups,
            limiter: context.hashTaskLimiter
        )
        let groups = Self.confirmedGroups(from: outcome.pieces, spans: Self.spans(of: sampledGroups))
        try Task.checkCancellation()
        if let cache = outcome.cache {
            await cache.flush()
        }
        return groups
    }

    /// 小文件的抽样结果就是全量结果，不再读一次，也不写入持久缓存。
    private func confirmPieces(
        sampledGroups: [(size: Int64, sampled: [(object: PhysicalObject, hash: String)])],
        limiter: AsyncLimiter
    ) async throws -> (pieces: [ConfirmedPiece], cache: FileHashCache?) {
        var direct: [ConfirmedPiece] = []
        var pending: [(order: Int, object: PhysicalObject, sampledHash: String)] = []
        var order = 0
        for group in sampledGroups {
            for entry in group.sampled {
                if entry.object.metadata.logicalSize <= Self.sampleChunkSize {
                    direct.append(ConfirmedPiece(
                        order: order,
                        object: entry.object,
                        sampledHash: entry.hash,
                        fullHash: entry.hash
                    ))
                } else {
                    pending.append((order, entry.object, entry.hash))
                }
                order += 1
            }
        }
        guard !pending.isEmpty else {
            return (direct.sorted { $0.order < $1.order }, hashCache)
        }
        let cache = hashCache ?? FileHashCache()
        let hashed = try await fullHashes(pending, cache: cache, limiter: limiter)
        return ((direct + hashed).sorted { $0.order < $1.order }, cache)
    }

    private func fullHashes(
        _ pending: [(order: Int, object: PhysicalObject, sampledHash: String)],
        cache: FileHashCache,
        limiter: AsyncLimiter
    ) async throws -> [ConfirmedPiece] {
        try await withThrowingTaskGroup(of: ConfirmedPiece?.self) { group in
            for entry in pending {
                group.addTask {
                    try await Self.fullHash(of: entry, cache: cache, limiter: limiter)
                }
            }
            var collected: [ConfirmedPiece] = []
            for try await piece in group {
                if let piece { collected.append(piece) }
            }
            return collected
        }
    }

    private static func fullHash(
        of entry: (order: Int, object: PhysicalObject, sampledHash: String),
        cache: FileHashCache,
        limiter: AsyncLimiter
    ) async throws -> ConfirmedPiece? {
        do {
            let fullHash = try await limiter.withPermit {
                try await cache.fullHash(for: entry.object.metadata)
            }
            return ConfirmedPiece(
                order: entry.order,
                object: entry.object,
                sampledHash: entry.sampledHash,
                fullHash: fullHash
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    private static func spans(
        of sampledGroups: [(size: Int64, sampled: [(object: PhysicalObject, hash: String)])]
    ) -> [(start: Int, end: Int)] {
        var spans: [(start: Int, end: Int)] = []
        var cursor = 0
        for group in sampledGroups {
            let start = cursor
            cursor += group.sampled.count
            spans.append((start, cursor))
        }
        return spans
    }

    private static func confirmedGroups(
        from pieces: [ConfirmedPiece],
        spans: [(start: Int, end: Int)]
    ) -> [ConfirmedGroup] {
        var groups: [ConfirmedGroup] = []
        var cursor = 0
        for span in spans {
            var batch: [(object: PhysicalObject, sampledHash: String, fullHash: String)] = []
            while cursor < pieces.count, pieces[cursor].order < span.end {
                let piece = pieces[cursor]
                if piece.order >= span.start {
                    batch.append((piece.object, piece.sampledHash, piece.fullHash))
                }
                cursor += 1
            }
            groups.append(contentsOf: Self.groups(in: batch))
        }
        return groups
    }

    private static func groups(
        in batch: [(object: PhysicalObject, sampledHash: String, fullHash: String)]
    ) -> [ConfirmedGroup] {
        var byHash: [String: [(object: PhysicalObject, sampledHash: String)]] = [:]
        var hashOrder: [String] = []
        for entry in batch {
            if byHash[entry.fullHash] == nil { hashOrder.append(entry.fullHash) }
            byHash[entry.fullHash, default: []].append((entry.object, entry.sampledHash))
        }
        return hashOrder.compactMap { hash in
            guard let objects = byHash[hash], objects.count >= 2 else { return nil }
            let distinctInodes = Set(objects.map {
                "\($0.object.metadata.identity.device):\($0.object.metadata.identity.inode)"
            })
            guard distinctInodes.count >= 2 else { return nil }
            return ConfirmedGroup(id: hash, objects: objects)
        }
    }
}
