import Foundation
import Darwin

/// 一个子扫描的产出：条目、未能读取的位置，以及是否被取消。
struct SubscanOutcome: Sendable {
    let items: [CleanableItem]
    let issues: [ScanIssue]
    let cancelled: Bool

    init(items: [CleanableItem] = [], issues: [ScanIssue] = [], cancelled: Bool = false) {
        self.items = items
        self.issues = issues
        self.cancelled = cancelled
    }

    static let cancelledOutcome = SubscanOutcome(cancelled: true)

    func appending(_ other: SubscanOutcome) -> SubscanOutcome {
        SubscanOutcome(
            items: items + other.items,
            issues: issues + other.issues,
            cancelled: cancelled || other.cancelled
        )
    }
}

/// 目录测量结果；测量不完整时附带问题记录。
struct MeasuredDirectory: Sendable {
    let size: Int64
    let issue: ScanIssue?
}

/// 模块内并行子扫描的公共做法：错误写入 `issues`，取消按取消传播。
///
/// 共享遍历快照遇到无读权限的目录不会抛错，而是返回 `completed == false`
/// 的测量；这里把它转换成问题记录，避免条目被静默丢弃。
enum SubscanSupport {
    /// 在文件任务许可内执行子扫描。非取消错误记为 `root` 的问题。
    static func run(
        root: String,
        limiter: AsyncLimiter,
        _ body: @Sendable () async throws -> SubscanOutcome
    ) async -> SubscanOutcome {
        do {
            return try await limiter.withPermit(body)
        } catch is CancellationError {
            return .cancelledOutcome
        } catch {
            return SubscanOutcome(issues: [issue(path: root, error: error)])
        }
    }

    /// 合并子扫描产出；任一子扫描被取消或当前任务已取消时抛出 `CancellationError`。
    static func combine(_ outcomes: [SubscanOutcome]) throws -> SubscanOutcome {
        let merged = outcomes.reduce(SubscanOutcome()) { $0.appending($1) }
        if merged.cancelled { throw CancellationError() }
        try Task.checkCancellation()
        return merged
    }

    /// 测量目录。只在取消时抛错；其他错误与不完整测量都转换为问题记录。
    static func measure(_ path: String, context: ScanContext) async throws -> MeasuredDirectory {
        let measurement: DirectorySizeMeasurement
        do {
            measurement = try await context.directoryMeasurement(at: path)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return MeasuredDirectory(size: 0, issue: issue(path: path, error: error))
        }
        guard !measurement.completed else {
            return MeasuredDirectory(size: measurement.allocatedBytes, issue: nil)
        }
        return MeasuredDirectory(size: measurement.allocatedBytes, issue: incompleteIssue(path: path))
    }

    /// 逐个测量存在的目录，大小大于 0 时由 `makeItem` 生成条目。
    /// 根路径本身是符号链接时不跟随、不产出条目。
    static func measuredItems(
        _ paths: [String],
        context: ScanContext,
        makeItem: (_ path: String, _ size: Int64) -> CleanableItem?
    ) async throws -> SubscanOutcome {
        var items: [CleanableItem] = []
        var issues: [ScanIssue] = []
        for path in paths {
            switch rootKind(path) {
            case .absent, .other:
                continue
            case .symbolicLink(let target):
                issues.append(ScanIssue(
                    path: path,
                    reason: .unsafeLocation,
                    message: "该位置是指向 \(target) 的符号链接，未统计"
                ))
            case .directory:
                let measured = try await measure(path, context: context)
                if let issue = measured.issue { issues.append(issue) }
                guard measured.size > 0, let item = makeItem(path, measured.size) else { continue }
                items.append(item)
            }
        }
        return SubscanOutcome(items: items, issues: issues)
    }

    /// 需要列出子目录的位置：存在但不可读时返回问题记录。
    static func listingIssue(at path: String) -> ScanIssue? {
        guard directoryExists(path), !isReadableDirectory(path) else { return nil }
        return ScanIssue(path: path, reason: .permissionDenied, message: "没有读取权限，未能列出其中内容")
    }

    static func issue(path: String, error: any Error) -> ScanIssue {
        if isPermissionError(error) {
            return ScanIssue(path: path, reason: .permissionDenied, message: "没有读取权限：\(error.localizedDescription)")
        }
        return ScanIssue(path: path, reason: .readFailed, message: "读取失败：\(error.localizedDescription)")
    }

    private static func incompleteIssue(path: String) -> ScanIssue {
        if !isReadableDirectory(path) {
            return ScanIssue(path: path, reason: .permissionDenied, message: "没有读取权限，未计入大小")
        }
        return ScanIssue(path: path, reason: .readFailed, message: "部分内容未能读取，大小可能偏小")
    }

    private static func isPermissionError(_ error: any Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileReadNoPermissionError { return true }
        if nsError.domain == NSPOSIXErrorDomain, [EACCES, EPERM].contains(Int32(nsError.code)) { return true }
        return false
    }

    private static func isReadableDirectory(_ path: String) -> Bool {
        access(path, R_OK | X_OK) == 0
    }

    private enum MeasuredRootKind {
        case absent
        case directory
        case other
        case symbolicLink(String)
    }

    /// 用 `lstat` 区分真实目录和符号链接，不跟随链接。
    private static func rootKind(_ path: String) -> MeasuredRootKind {
        var info = stat()
        guard lstat(path, &info) == 0 else { return .absent }
        let mode = info.st_mode & S_IFMT
        if mode == S_IFLNK {
            let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) ?? "未知"
            return .symbolicLink(target)
        }
        if mode == S_IFDIR { return .directory }
        return .other
    }

    private static func directoryExists(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}
