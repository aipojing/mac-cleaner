import Foundation

/// AI 响应未通过本地校验的原因。整批失败时作为错误抛出；
/// 单条失败时随 `AIAssessmentBatch.failures` 返回。
/// 关联值只包含字段名，不含模型原文或用户数据，可安全写入日志。
public enum AIResponseFailure: Error, Equatable, Sendable {
    /// 没有 `submit_assessments` 工具调用（模型未按结构化格式返回）。
    case missingToolCall
    /// `finish_reason == "length"`：输出被截断。
    case truncated
    /// 响应体或工具参数 JSON 无法解析（常见于截断）。
    case malformedPayload
    /// 枚举字段缺失或取值不在允许范围（risk / recommendation / confidence）。
    case invalidValue(field: String)
    /// 文本字段缺失或不符合 `AIAssessment` 的长度/数量约束。
    case invalidText(field: String)

    /// 面向用户的提示，按大类区分。
    public var userMessage: String {
        switch self {
        case .missingToolCall:
            "AI 未按要求的格式返回，请重试"
        case .truncated, .malformedPayload:
            "AI 返回内容不完整，请重试"
        case .invalidValue:
            "AI 返回了无法识别的结论，请重试"
        case .invalidText:
            "AI 返回的说明不符合要求，请重试"
        }
    }

    /// 日志用的稳定原因码（不含用户数据）。
    public var logCode: String {
        switch self {
        case .missingToolCall: "missing-tool-call"
        case .truncated: "truncated"
        case .malformedPayload: "malformed-payload"
        case .invalidValue(let field): "invalid-value:\(field)"
        case .invalidText(let field): "invalid-text:\(field)"
        }
    }

    /// 把 `AIAssessment` 初始化器的约束错误映射为具体字段。
    static func from(_ error: AssessmentValidationError) -> AIResponseFailure {
        switch error {
        case .emptySubjectID: .invalidText(field: "subject_id")
        case .invalidSummaryLength: .invalidText(field: "summary")
        case .invalidExplanationLength: .invalidText(field: "explanation")
        case .invalidEvidence: .invalidText(field: "evidence")
        case .mismatchedSubjects: .malformedPayload
        }
    }
}

/// 一次 provider 调用的逐条结果：通过校验的结论，以及能对上 subject
/// 但字段不合格的条目原因。两者都没有的 subject 表示响应缺少该对象。
public struct AIAssessmentBatch: Equatable, Sendable {
    public let assessments: [AIAssessment]
    /// subjectID → 失败原因。
    public let failures: [String: AIResponseFailure]

    public init(assessments: [AIAssessment], failures: [String: AIResponseFailure] = [:]) {
        self.assessments = assessments
        self.failures = failures
    }
}
