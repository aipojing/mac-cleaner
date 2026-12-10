import Darwin
import Foundation

/// 一次共用遍历的结果。两边都按自己的规则过滤，条目内容与单独遍历一致。
package struct SharedHomeWalk: Sendable {
    let artifactMatches: [ProjectArtifactMatch]
    let largeFiles: [FileMetadata]
}

/// 同一次扫描内按规范路径保存共用遍历。没有记录的根仍由模块自己打开。
package final class SharedWalkCache: @unchecked Sendable {
    private let lock = NSLock()
    private var walks: [String: SharedHomeWalk] = [:]

    func store(_ walk: SharedHomeWalk, for root: String) {
        let key = ProjectRootValidator.canonical(root)
        lock.lock()
        walks[key] = walk
        lock.unlock()
    }

    func walk(for root: String) -> SharedHomeWalk? {
        let key = ProjectRootValidator.canonical(root)
        lock.lock()
        defer { lock.unlock() }
        return walks[key]
    }
}

enum SharedWalkPlanner {
    /// 两个模块都在、且大文件的根属于项目产物的生效根时，先走一遍共用遍历。
    static func fill(
        _ cache: SharedWalkCache,
        modules: [any CleanerModule],
        executor: FileTraversalExecutor,
        onLargeFileUpdate: (@Sendable (LargeFileScanUpdate) -> Void)?
    ) async throws {
        let artifacts = modules.compactMap { $0 as? ProjectArtifactsModule }
        let larges = modules.compactMap { $0 as? LargeFileScannerModule }
        guard let artifact = artifacts.first, artifacts.count == 1,
              let large = larges.first, larges.count == 1 else { return }
        // 打开模块自己会打开的那条路径。再规范化一次会把 /private/var 收成 /var，
        // fts 记下来的路径就和单独遍历对不上。
        let largeRoot = large.scanRootPath
        let artifactRoots = artifact.effectiveRoots().roots
        let sameDirectory = artifactRoots.contains { root in
            ProjectRootValidator.canonical(root) == ProjectRootValidator.canonical(largeRoot)
        }
        guard sameDirectory else { return }
        let walk = try await SharedHomeTraversal.walk(
            root: largeRoot,
            home: ProjectRootValidator.canonical(artifact.homePath),
            minimumAllocatedSize: large.minimumAllocatedSize,
            limit: large.resultLimit,
            executor: executor,
            onLargeFileUpdate: onLargeFileUpdate,
            makeItem: { large.makeItem(from: $0) }
        )
        cache.store(walk, for: largeRoot)
    }
}

enum SharedHomeTraversal {
    static func walk(
        root: String,
        home: String,
        minimumAllocatedSize: Int64,
        limit: Int,
        executor: FileTraversalExecutor,
        onLargeFileUpdate: (@Sendable (LargeFileScanUpdate) -> Void)?,
        makeItem: @escaping @Sendable (FileMetadata) -> CleanableItem
    ) async throws -> SharedHomeWalk {
        try await executor.run { cancellation in
            try traverse(
                root: root,
                home: home,
                minimumAllocatedSize: minimumAllocatedSize,
                limit: limit,
                executor: executor,
                cancellation: cancellation,
                onLargeFileUpdate: onLargeFileUpdate,
                makeItem: makeItem
            )
        }
    }

    private static func traverse(
        root: String,
        home: String,
        minimumAllocatedSize: Int64,
        limit: Int,
        executor: FileTraversalExecutor,
        cancellation: TraversalCancellationToken,
        onLargeFileUpdate: (@Sendable (LargeFileScanUpdate) -> Void)?,
        makeItem: @escaping @Sendable (FileMetadata) -> CleanableItem
    ) throws -> SharedHomeWalk {
        guard let cPath = strdup(root) else {
            return SharedHomeWalk(artifactMatches: [], largeFiles: [])
        }
        defer { free(cPath) }
        var paths: [UnsafeMutablePointer<CChar>?] = [cPath, nil]
        guard let fts = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else {
            return SharedHomeWalk(artifactMatches: [], largeFiles: [])
        }
        defer { fts_close(fts) }
        executor.noteRootOpened(root)

        var state = WalkState(
            home: home,
            minimumAllocatedSize: minimumAllocatedSize,
            limit: limit,
            onLargeFileUpdate: onLargeFileUpdate,
            makeItem: makeItem
        )
        while let entry = fts_read(fts) {
            executor.didReadTraversalEntry(cancellation)
            try cancellation.checkCancellation()
            state.consume(entry, fts: fts)
        }
        state.finish()
        return SharedHomeWalk(artifactMatches: state.matches, largeFiles: state.heap.sortedDescending())
    }
}

/// 遍历中的两边水位。锁不需要：整段 fts 在一个任务里同步跑。
private struct WalkState {
    let home: String
    let minimumAllocatedSize: Int64
    let onLargeFileUpdate: (@Sendable (LargeFileScanUpdate) -> Void)?
    let makeItem: (FileMetadata) -> CleanableItem
    var heap: TopNHeap<FileMetadata>
    var publisher: LargeFileUpdatePublisher<LargeFileScanUpdate>?
    var matches: [ProjectArtifactMatch] = []
    var artifactIgnore: Int?
    var largeIgnore: Int?
    var matchedFileCount = 0
    var matchedAllocatedSize: Int64 = 0
    var countedIdentities: Set<String> = []

    init(
        home: String,
        minimumAllocatedSize: Int64,
        limit: Int,
        onLargeFileUpdate: (@Sendable (LargeFileScanUpdate) -> Void)?,
        makeItem: @escaping (FileMetadata) -> CleanableItem
    ) {
        self.home = home
        self.minimumAllocatedSize = minimumAllocatedSize
        self.onLargeFileUpdate = onLargeFileUpdate
        self.makeItem = makeItem
        self.heap = TopNHeap(capacity: limit, score: \.allocatedSize, tieBreak: \.path)
        self.publisher = onLargeFileUpdate.map { handler in
            LargeFileUpdatePublisher(
                minimumInterval: 0.2,
                now: { ProcessInfo.processInfo.systemUptime },
                deliver: handler
            )
        }
    }

    mutating func consume(_ entry: UnsafeMutablePointer<FTSENT>, fts: UnsafeMutablePointer<FTS>) {
        let level = Int(entry.pointee.fts_level)
        if let bound = artifactIgnore, level <= bound { artifactIgnore = nil }
        if let bound = largeIgnore, level <= bound { largeIgnore = nil }
        if entry.pointee.fts_info == FTS_D {
            consumeDirectory(entry, fts: fts, level: level)
            return
        }
        guard entry.pointee.fts_info == FTS_F, largeIgnore == nil else { return }
        consumeFile(entry)
    }

    mutating func finish() {
        let update = snapshot(isFinal: true)
        publisher?.finish(update)
    }

    private mutating func consumeDirectory(
        _ entry: UnsafeMutablePointer<FTSENT>,
        fts: UnsafeMutablePointer<FTS>,
        level: Int
    ) {
        let path = String(cString: entry.pointee.fts_path)
        let name = FTSEntryName.string(entry)
        let effect = Self.effect(
            path: path,
            name: name,
            level: level,
            home: home,
            artifactAlreadyIgnored: artifactIgnore != nil,
            largeAlreadyIgnored: largeIgnore != nil
        )
        if let match = effect.match {
            matches.append(match)
        }
        if effect.skipChildren {
            fts_set(fts, entry, FTS_SKIP)
            return
        }
        if effect.ignoreArtifacts, artifactIgnore == nil { artifactIgnore = level }
        if effect.ignoreLargeFiles, largeIgnore == nil { largeIgnore = level }
        if effect.reportArtifactProgress {
            ScanProgress.shared.report(path: path)
        }
    }

    private struct Effect {
        var match: ProjectArtifactMatch?
        var skipChildren = false
        var ignoreArtifacts = false
        var ignoreLargeFiles = false
        var reportArtifactProgress = false
    }

    private static func effect(
        path: String,
        name: String,
        level: Int,
        home: String,
        artifactAlreadyIgnored: Bool,
        largeAlreadyIgnored: Bool
    ) -> Effect {
        var effect = Effect()
        var artifactSkip = artifactAlreadyIgnored
        if !artifactAlreadyIgnored, level > 0 {
            switch ProjectArtifactDiscovery.decision(home: home, directory: path) {
            case .skip:
                artifactSkip = true
            case .match(let match):
                artifactSkip = true
                effect.match = match
            case .descend:
                effect.reportArtifactProgress = true
            }
        }
        let largeSkip = largeAlreadyIgnored
            || LargeFileScannerModule.skipsTraversedDirectory(name: name, level: level, path: path)
        effect.skipChildren = artifactSkip && largeSkip
        effect.ignoreArtifacts = artifactSkip && !effect.skipChildren
        effect.ignoreLargeFiles = largeSkip && !effect.skipChildren
        if effect.skipChildren { effect.reportArtifactProgress = false }
        return effect
    }

    private mutating func consumeFile(_ entry: UnsafeMutablePointer<FTSENT>) {
        let filePath = String(cString: entry.pointee.fts_path)
        guard let metadata = LargeFileScannerModule.metadataIfLargeEnough(
            entry.pointee.fts_statp.pointee,
            path: filePath,
            minimumAllocatedSize: minimumAllocatedSize
        ) else { return }
        matchedFileCount += 1
        if countedIdentities.insert("\(entry.pointee.fts_statp.pointee.st_dev):\(entry.pointee.fts_statp.pointee.st_ino)").inserted {
            matchedAllocatedSize += metadata.allocatedSize
        }
        heap.insert(metadata)
        ScanProgress.shared.report(path: filePath)
        let update = snapshot(isFinal: false)
        publisher?.submit(update)
    }

    private func snapshot(isFinal: Bool) -> LargeFileScanUpdate {
        LargeFileScanUpdate(
            items: heap.sortedDescending().map(makeItem),
            matchedFileCount: matchedFileCount,
            matchedAllocatedSize: matchedAllocatedSize,
            isFinal: isFinal
        )
    }
}
