import Foundation

public struct CleanupReport: Sendable {
    public let module: ModuleIdentifier
    public let deletedItems: [CleanedItem]
    public let failedItems: [FailedItem]
    public let dryRun: Bool
    /// 已通过执行前验证、已预览或成功处理条目的预计大小；失败项不计入。
    public let expectedSize: Int64
    /// 已验证永久删除后实际确认释放的大小。
    public let actualFreed: Int64
    /// 需要告知用户的补充说明（例如容器虚拟机磁盘清理前后的宿主机占用）。
    public let notes: [String]

    public init(
        module: ModuleIdentifier,
        deletedItems: [CleanedItem] = [],
        failedItems: [FailedItem] = [],
        dryRun: Bool = false,
        expectedSize: Int64? = nil,
        actualFreed: Int64? = nil,
        notes: [String] = []
    ) {
        self.module = module
        self.notes = notes
        self.deletedItems = deletedItems
        self.failedItems = failedItems
        self.dryRun = dryRun
        self.expectedSize = expectedSize ?? deletedItems.reduce(0) { $0 + $1.expectedSize }
        self.actualFreed = actualFreed ?? deletedItems.reduce(0) { $0 + $1.actualFreed }
    }

    @available(*, deprecated, message: "Use actualFreed instead")
    public var totalFreed: Int64 {
        actualFreed
    }

    public var successCount: Int { deletedItems.count }
    public var failureCount: Int { failedItems.count }

    /// 已确认移到废纸篓的大小（未真正释放磁盘空间）。
    public var trashedSize: Int64 {
        deletedItems.filter { $0.movedToTrash && $0.verified }
            .reduce(0) { $0 + $1.expectedSize }
    }

    /// 成功条目里有无法在删除时测量、因而沿用扫描预估的永久删除。
    public var freedIsEstimated: Bool {
        deletedItems.contains(where: \.freedIsEstimated)
    }

    /// 预计与实际的差异（正值=少于预期，负值=多于预期）
    /// 注意：移到废纸篓的文件未真正释放磁盘空间，不计入 actualFreed，
    /// 但也不应算作差异，故从 expectedSize 中扣除 trashedSize。
    public var discrepancy: Int64 {
        expectedSize - actualFreed - trashedSize
    }

    /// 是否有权限相关的失败
    public var hasPermissionFailures: Bool {
        failedItems.contains { $0.reason == .permissionDenied }
    }
}

public struct CleanedItem: Sendable {
    public let path: String
    /// 执行前记录的预计大小。
    public let expectedSize: Int64
    /// 删除后实际释放大小（永久删除才算真正释放）
    public let actualFreed: Int64
    /// 是否经过删除后验证确认已删除
    public let verified: Bool
    /// 是否移到了废纸篓（磁盘空间未真正释放，需清空废纸篓）
    public let movedToTrash: Bool
    /// 实际释放沿用了扫描预估，删除时没有测到已分配字节。
    public let freedIsEstimated: Bool

    public static func previewed(path: String, expectedSize: Int64) -> Self {
        .init(
            path: path,
            expectedSize: expectedSize,
            actualFreed: 0,
            verified: false,
            movedToTrash: false,
            freedIsEstimated: false
        )
    }

    /// `measuredFreed` 是删除时累计的已分配字节。未提供且已验证时，
    /// 沿用扫描预估并标为预估（模拟器、`go clean` 等没有文件可 stat 的条目）。
    public static func permanentlyRemoved(
        path: String,
        expectedSize: Int64,
        verified: Bool,
        measuredFreed: Int64? = nil
    ) -> Self {
        let actualFreed: Int64
        let estimated: Bool
        if !verified {
            actualFreed = 0
            estimated = false
        } else if let measuredFreed {
            actualFreed = measuredFreed
            estimated = false
        } else {
            actualFreed = expectedSize
            estimated = true
        }
        return .init(
            path: path,
            expectedSize: expectedSize,
            actualFreed: actualFreed,
            verified: verified,
            movedToTrash: false,
            freedIsEstimated: estimated
        )
    }

    /// 容器运行时 prune：没有文件可 stat，以 docker 报告的回收量为实际释放
    /// （虚拟机内的空间；宿主机占用是否下降见报告说明）。无法解析时记为未验证。
    public static func runtimePruned(
        path: String,
        expectedSize: Int64,
        reclaimedBytes: Int64?
    ) -> Self {
        .init(
            path: path,
            expectedSize: expectedSize,
            actualFreed: reclaimedBytes ?? 0,
            verified: reclaimedBytes != nil,
            movedToTrash: false,
            freedIsEstimated: false
        )
    }

    public static func movedToTrash(
        path: String,
        expectedSize: Int64,
        verified: Bool
    ) -> Self {
        .init(
            path: path,
            expectedSize: expectedSize,
            actualFreed: 0,
            verified: verified,
            movedToTrash: true,
            freedIsEstimated: false
        )
    }

    private init(
        path: String,
        expectedSize: Int64,
        actualFreed: Int64,
        verified: Bool,
        movedToTrash: Bool,
        freedIsEstimated: Bool
    ) {
        self.path = path
        self.expectedSize = expectedSize
        self.actualFreed = actualFreed
        self.verified = verified
        self.movedToTrash = movedToTrash
        self.freedIsEstimated = freedIsEstimated
    }
}

/// 删除失败的结构化原因
public enum FailureReason: String, Sendable {
    /// 权限不足（FDA 未开启或目录受保护）
    case permissionDenied = "permission_denied"
    /// 文件被其他进程占用
    case fileInUse = "file_in_use"
    /// 扫描后文件已被删除或移动
    case notFound = "not_found"
    /// 磁盘空间不足（移动到废纸篓时）
    case diskFull = "disk_full"
    /// 目标未通过本地安全校验（越界、受保护路径、符号链接等）
    case unsafeTarget = "unsafe_target"
    /// 目标身份（device/inode/类型）与扫描时不一致
    case identityChanged = "identity_changed"
    /// 无法确认目标身份
    case identityUnavailable = "identity_unavailable"
    /// 文件内容（修改时间/大小）在扫描后发生变化
    case contentModified = "content_modified"
    /// 无法把目标安全隔离到同父目录的私有 stage。
    case stagingFailed = "staging_failed"
    /// 删除失败且自动回滚不能安全恢复原名，需要人工恢复。
    case recoveryRequired = "recovery_required"
    /// 应用本体未移除，关联残留未执行删除。
    case appNotRemoved = "app_not_removed"
    /// 其他未知错误
    case unknown = "unknown"

    public var localizedDescription: String {
        switch self {
        case .permissionDenied: return "权限不足，请开启完全磁盘访问权限"
        case .fileInUse: return "文件正在被其他程序使用"
        case .notFound: return "文件已被移动或删除"
        case .diskFull: return "磁盘空间不足"
        case .unsafeTarget: return "本地安全校验未通过，已拒绝执行"
        case .identityChanged: return "文件在扫描后已被替换，已拒绝执行"
        case .identityUnavailable: return "无法确认文件身份，已拒绝执行"
        case .contentModified: return "文件内容在扫描后已变化，已拒绝执行"
        case .stagingFailed: return "无法安全隔离目标，原文件未删除"
        case .recoveryRequired: return "自动回滚失败，请从隔离路径恢复"
        case .appNotRemoved: return "应用本体未移除，已跳过"
        case .unknown: return "未知错误"
        }
    }
}

public struct FailedItem: Sendable {
    public let path: String
    public let error: String
    public let reason: FailureReason
    public let expectedSize: Int64
    public let recoveryPath: String?

    public init(path: String, error: String) {
        self.path = path
        self.error = error
        self.reason = Self.classifyError(error)
        self.expectedSize = 0
        self.recoveryPath = nil
    }

    public init(
        path: String,
        error: String,
        reason: FailureReason,
        expectedSize: Int64 = 0,
        recoveryPath: String? = nil
    ) {
        self.path = path
        self.error = error
        self.reason = reason
        self.expectedSize = expectedSize
        self.recoveryPath = recoveryPath
    }

    /// 根据错误信息自动分类失败原因
    private static func classifyError(_ error: String) -> FailureReason {
        let lower = error.lowercased()
        if lower.contains("permission denied") || lower.contains("operation not permitted")
            || lower.contains("not permitted") {
            return .permissionDenied
        }
        if lower.contains("resource busy") || lower.contains("file is locked")
            || lower.contains("in use") {
            return .fileInUse
        }
        if lower.contains("no such file") || lower.contains("does not exist")
            || lower.contains("not found") {
            return .notFound
        }
        if lower.contains("no space") || lower.contains("disk full") {
            return .diskFull
        }
        return .unknown
    }
}
