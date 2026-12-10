import Foundation

/// 扫描过程中未能读取或被丢弃的位置。只记录事实，不影响其余条目的产出。
public struct ScanIssue: Sendable, Equatable, Codable {
    public enum Reason: String, Sendable, Equatable, Codable {
        /// 权限不足
        case permissionDenied = "permission-denied"
        /// 读取失败
        case readFailed = "read-failed"
        /// 命令不可用
        case commandUnavailable = "command-unavailable"
        /// 配置的扫描根不合法（不存在、相对路径、系统目录等），已丢弃
        case invalidScanRoot = "invalid-scan-root"
        /// 工具报告的位置不安全（例如 GOMODCACHE 指向主目录），不产出条目
        case unsafeLocation = "unsafe-location"
        /// 运行时（例如 docker 上下文对应的虚拟机）未运行或无法连接
        case runtimeUnavailable = "runtime-unavailable"
        /// 外部命令在时限内未完成（例如 docker daemon 卡住）
        case timedOut = "timed-out"
        /// 文件尚未下载到本机（iCloud `SF_DATALESS`），已跳过内容读取
        case dataless = "dataless"
        /// 整个模块扫描抛错，没有产出候选
        case moduleFailed = "module-failed"
    }

    public let path: String
    public let reason: Reason
    public let message: String

    public init(path: String, reason: Reason, message: String) {
        self.path = path
        self.reason = reason
        self.message = message
    }
}
