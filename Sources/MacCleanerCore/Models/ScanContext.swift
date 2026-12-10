import Foundation

/// 一次扫描的共享上下文：所有模块通过同一个 metadata index 和
/// 并发限制器访问文件系统，避免重复 lstat 和无界并发。
public struct ScanContext: Sendable {
    /// 单次扫描的文件元数据快照索引（同一路径最多读取一次）。
    public let metadataIndex: FileMetadataIndex
    /// 单次扫描共享的目录遍历快照。
    public let traversalStore: TraversalSnapshotStore
    /// 文件系统任务并发许可（目录枚举、大小统计等）。
    public let fileTaskLimiter: AsyncLimiter
    /// full hash 任务并发许可（默认 4，防止大文件 IO 打满磁盘）。
    public let hashTaskLimiter: AsyncLimiter
    /// 大文件扫描的实时快照处理器；nil 时不产生任何临时 UI 数据。
    public let onLargeFileUpdate: (@Sendable (LargeFileScanUpdate) -> Void)?
    /// 同一次扫描里、扫描根相同时，项目产物与大文件共用的遍历结果。
    package let sharedWalks = SharedWalkCache()

    /// 文件系统任务默认并发上限：min(max(activeProcessorCount, 2), 8)。
    public static var defaultFileTaskLimit: Int {
        min(max(ProcessInfo.processInfo.activeProcessorCount, 2), 8)
    }

    public static let defaultHashTaskLimit = 4

    /// 通过共享元数据索引记录文件身份：同一路径在一次扫描中
    /// 最多执行一次 lstat（跨模块去重由索引保证）。
    public func recordIdentities(of items: [CleanableItem]) async -> [CleanableItem] {
        var result: [CleanableItem] = []
        result.reserveCapacity(items.count)
        for item in items {
            result.append(await item.recordingIdentity(via: metadataIndex))
        }
        return result
    }

    /// 返回目录的共享测量结果；未记录的目录以不完整的零值表示。
    public func directoryMeasurement(at path: String) async throws -> DirectorySizeMeasurement {
        try await traversalStore.measurement(at: path) ?? DirectorySizeMeasurement(
            allocatedBytes: 0,
            entryCount: 0,
            completed: false
        )
    }

    /// 测量目录，并在同一次遍历中得到若干后代目录的测量（例如 Rust `target`
    /// 与其 `incremental`）。未记录的路径以不完整的零值表示。
    public func directoryMeasurements(
        at path: String,
        including subtrees: [String]
    ) async throws -> [String: DirectorySizeMeasurement] {
        let measured = try await traversalStore.measurements(at: path, including: subtrees)
        let missing = DirectorySizeMeasurement(allocatedBytes: 0, entryCount: 0, completed: false)
        var result: [String: DirectorySizeMeasurement] = [:]
        for requested in [path] + subtrees {
            result[requested] = measured[requested] ?? missing
        }
        return result
    }

    public init(
        metadataIndex: FileMetadataIndex = FileMetadataIndex(),
        traversalStore: TraversalSnapshotStore = TraversalSnapshotStore(roots: []),
        fileTaskLimit: Int = ScanContext.defaultFileTaskLimit,
        hashTaskLimit: Int = ScanContext.defaultHashTaskLimit,
        onLargeFileUpdate: (@Sendable (LargeFileScanUpdate) -> Void)? = nil
    ) {
        self.metadataIndex = metadataIndex
        self.traversalStore = traversalStore
        self.fileTaskLimiter = AsyncLimiter(limit: fileTaskLimit)
        self.hashTaskLimiter = AsyncLimiter(limit: hashTaskLimit)
        self.onLargeFileUpdate = onLargeFileUpdate
    }
}
