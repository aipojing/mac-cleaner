import Darwin
import Foundation

/// `TraversalSnapshotBuilder` 的遍历热路径状态。
///
/// 每条 fts 记录都会经过 `consume(_:)`（真实缓存目录可达数百万条），所以这里
/// 有意使用局部可变状态和按 `fts_level` 索引的数组栈：
/// - 目录累加器是栈：`frames[i]` 是第 i 层的祖先目录，文件直接累加到栈顶，
///   不再为每个条目求父路径、按路径字符串查字典；
/// - 只有目录条目构造路径字符串（快照按目录路径索引）；
/// - 硬链接去重只对 `st_nlink > 1` 的对象查集合（`HardLinkLedger`）；
/// - 进度按目录上报。
///
/// 语义与改动前逐项一致（见 `TraversalSnapshotEquivalenceTests`）：
/// - `entryCount` 统计非目录条目与无法读取/无法 stat 的条目，目录本身不计；
/// - 无法读取的目录（`FTS_DNR`）记为不完整的零值测量，父目录也标记为不完整；
/// - 默认记账模式的 `identities` 只含目录（含无法读取的目录）；
///   `residualPhysicalObjects` 模式额外记录每个非目录条目的身份，输出与改动前一致
///   （见 `recordEntryIdentity`）。
struct TraversalSnapshotAccumulator {
    private struct DirectoryFrame {
        let path: String
        var allocatedBytes: Int64 = 0
        var entryCount = 0
        var completed = true
    }

    private let root: String
    private let objectAccounting: TraversalObjectAccounting
    private let progress = ScanProgress.shared
    private var frames: [DirectoryFrame] = []
    private var directories: [String: DirectorySizeMeasurement] = [:]
    private var identities: [String: FileIdentity] = [:]
    private var objectRecords: [TraversalObjectRecord] = []
    private var ledger = HardLinkLedger()
    private var visitedEntryCount = 0

    init(root: String, objectAccounting: TraversalObjectAccounting) {
        self.root = root
        self.objectAccounting = objectAccounting
    }

    mutating func consume(_ entry: UnsafeMutablePointer<FTSENT>) {
        let info = Int32(entry.pointee.fts_info)
        let level = Int(entry.pointee.fts_level)
        if info != FTS_DP {
            visitedEntryCount += 1
        }

        switch info {
        case FTS_D:
            enterDirectory(entry, level: level)
        case FTS_DP:
            leaveDirectory(level: level)
        case FTS_F, FTS_SL, FTS_SLNONE:
            addObject(entry, level: level, kind: info == FTS_F ? .regularFile : .symbolicLink)
        case FTS_DNR, FTS_ERR, FTS_NS:
            recordUnreadable(entry, level: level, info: info)
        default:
            if objectAccounting == .residualPhysicalObjects, let statPointer = entry.pointee.fts_statp {
                recordEntryIdentity(path: path(of: entry, level: level), statPointer.pointee, kind: .other)
            }
            addToParent(bytes: 0, level: level)
        }
    }

    func snapshot() -> TraversalSnapshot {
        var directories = directories
        if directories[root] == nil {
            directories[root] = DirectorySizeMeasurement(allocatedBytes: 0, entryCount: 0, completed: false)
        }
        guard objectAccounting == .residualPhysicalObjects else {
            return TraversalSnapshot(
                root: root,
                directories: directories,
                identities: identities,
                visitedEntryCount: visitedEntryCount
            )
        }
        return TraversalSnapshot(
            root: root,
            directories: directories,
            identities: identities,
            visitedEntryCount: visitedEntryCount,
            objectRecords: objectRecords
        )
    }

    // MARK: - 条目处理

    private mutating func enterDirectory(_ entry: UnsafeMutablePointer<FTSENT>, level: Int) {
        let directoryPath = path(of: entry, level: level)
        discardFrames(deeperThan: level)
        frames.append(DirectoryFrame(path: directoryPath))
        identities[directoryPath] = Self.identity(entry.pointee.fts_statp.pointee, kind: .directory)
        progress.report(path: directoryPath)
    }

    private mutating func leaveDirectory(level: Int) {
        guard frames.count == level + 1, let frame = frames.popLast() else { return }
        directories[frame.path] = DirectorySizeMeasurement(
            allocatedBytes: frame.allocatedBytes,
            entryCount: frame.entryCount,
            completed: frame.completed
        )
        guard let parent = frames.indices.last else { return }
        frames[parent].allocatedBytes += frame.allocatedBytes
        frames[parent].entryCount += frame.entryCount
        frames[parent].completed = frames[parent].completed && frame.completed
    }

    private mutating func addObject(
        _ entry: UnsafeMutablePointer<FTSENT>,
        level: Int,
        kind: FileObjectKind
    ) {
        let value = entry.pointee.fts_statp.pointee
        let bytes = ledger.countedBytes(value)
        if objectAccounting == .residualPhysicalObjects {
            let objectPath = path(of: entry, level: level)
            recordEntryIdentity(path: objectPath, value, kind: kind)
            objectRecords.append(TraversalObjectRecord(
                path: objectPath,
                device: UInt64(value.st_dev),
                inode: UInt64(value.st_ino),
                allocatedBytes: max(0, Int64(value.st_blocks)) * 512,
                linkCount: UInt64(value.st_nlink)
            ))
        }
        addToParent(bytes: bytes, level: level)
    }

    /// 无法读取的目录（`FTS_DNR`）、遍历错误（`FTS_ERR`）与无法 stat（`FTS_NS`）。
    /// `FTS_DNR` 之前 fts 已经为同一目录返回过 `FTS_D`，但之后不会再有 `FTS_DP`，
    /// 所以先丢弃那个目录压入的栈帧。
    private mutating func recordUnreadable(
        _ entry: UnsafeMutablePointer<FTSENT>,
        level: Int,
        info: Int32
    ) {
        discardFrames(deeperThan: level)
        if let parent = parentIndex(level: level) {
            frames[parent].entryCount += 1
            frames[parent].completed = false
        }
        guard info == FTS_DNR else { return }
        let directoryPath = path(of: entry, level: level)
        if let statPointer = entry.pointee.fts_statp {
            identities[directoryPath] = Self.identity(statPointer.pointee, kind: .directory)
        }
        directories[directoryPath] = DirectorySizeMeasurement(
            allocatedBytes: 0,
            entryCount: 0,
            completed: false
        )
    }

    // MARK: - 栈与路径

    private mutating func addToParent(bytes: Int64, level: Int) {
        discardFrames(deeperThan: level)
        guard let parent = parentIndex(level: level) else { return }
        frames[parent].allocatedBytes += bytes
        frames[parent].entryCount += 1
    }

    /// 第 `level` 层条目的父目录栈帧；父目录没有栈帧（例如根本身）时为 nil。
    private func parentIndex(level: Int) -> Int? {
        guard level > 0, frames.count == level else { return nil }
        return level - 1
    }

    /// 栈里只保留第 0..<level 层，即第 `level` 层条目的祖先。
    private mutating func discardFrames(deeperThan level: Int) {
        if frames.count > level {
            frames.removeLast(frames.count - level)
        }
    }

    /// 根条目直接用规范化后的根路径；后代路径就是 fts 拼出的路径。
    private func path(of entry: UnsafeMutablePointer<FTSENT>, level: Int) -> String {
        level == 0 ? root : String(cString: entry.pointee.fts_path)
    }

    /// 记录非目录条目的身份，只在 `residualPhysicalObjects` 模式下进行。
    /// 默认模式的读者（`TraversalSnapshotStore` 的测量、候选身份由 `FileMetadataIndex` 单独读取）
    /// 只需要目录身份；逐文件记录会让快照内存随文件数线性增长。
    private mutating func recordEntryIdentity(path: String, _ value: stat, kind: FileObjectKind) {
        guard objectAccounting == .residualPhysicalObjects else { return }
        identities[path] = Self.identity(value, kind: kind)
    }

    private static func identity(_ value: stat, kind: FileObjectKind) -> FileIdentity {
        FileIdentity(device: UInt64(value.st_dev), inode: UInt64(value.st_ino), kind: kind)
    }
}
