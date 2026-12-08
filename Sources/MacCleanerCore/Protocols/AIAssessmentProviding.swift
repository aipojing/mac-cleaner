import Foundation

/// AI provider 边界。实现只返回解释、风险和建议，
/// 不参与选择、删除或进程终止。
public protocol AIAssessmentProviding: Sendable {
    /// 结构层面失败（无工具调用、无法解析、被截断）整批抛出 `AIResponseFailure`；
    /// 能解析出条目时逐条返回结论或失败原因，缺失的 subject 两者都不出现。
    func assess(_ subjects: [AIAssessmentSubject]) async throws -> AIAssessmentBatch
}

/// 连接检查边界。请求只携带凭据，不构造 subject、prompt 或缓存记录。
public protocol DeepSeekConnectionChecking: Sendable {
    func checkConnection() async throws
}
