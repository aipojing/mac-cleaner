import Foundation
import os

/// 把 DeepSeek 响应校验为逐 subject 的结论。
///
/// - 结构层面失败（响应体/工具参数无法解析、没有工具调用、被截断）整批抛出。
/// - 能解析出条目时逐条处理：按 subject_id 对回本地 subject，fingerprint 一律取本地值；
///   未知 subject_id 忽略；同一 subject 多条时取第一条合格的。
/// - 日志只记录原因码、字段名、模型名和数量，不记录模型原文、路径或 key。
struct DeepSeekResponseValidator {
    private static let logger = Logger(subsystem: "com.maccleaner.core", category: "AIAnalysis")

    let now: @Sendable () -> Date

    func validate(data: Data, against subjects: [AIAssessmentSubject]) throws -> AIAssessmentBatch {
        let response: DeepSeekChatResponse
        do {
            response = try JSONDecoder().decode(DeepSeekChatResponse.self, from: data)
        } catch {
            throw logged(.malformedPayload, model: nil, batchSize: subjects.count)
        }
        let payloads = try extractPayloads(from: response, batchSize: subjects.count)
        let batch = assess(payloads, against: subjects, model: response.model)
        logPartialFailures(batch, model: response.model, batchSize: subjects.count)
        return batch
    }

    // MARK: - 结构层

    private func extractPayloads(
        from response: DeepSeekChatResponse,
        batchSize: Int
    ) throws -> [SubmitAssessmentsArguments.AssessmentPayload] {
        if response.choices.contains(where: { $0.finishReason == "length" }) {
            throw logged(.truncated, model: response.model, batchSize: batchSize)
        }
        let toolCall = response.choices
            .flatMap { $0.message.toolCalls ?? [] }
            .first { $0.function.name == DeepSeekRequestSchema.toolName }
        guard let toolCall else {
            throw logged(.missingToolCall, model: response.model, batchSize: batchSize)
        }
        do {
            return try JSONDecoder().decode(
                SubmitAssessmentsArguments.self,
                from: Data(toolCall.function.arguments.utf8)
            ).assessments
        } catch {
            throw logged(.malformedPayload, model: response.model, batchSize: batchSize)
        }
    }

    // MARK: - 逐条

    private func assess(
        _ payloads: [SubmitAssessmentsArguments.AssessmentPayload],
        against subjects: [AIAssessmentSubject],
        model: String
    ) -> AIAssessmentBatch {
        let candidatesByID = Dictionary(grouping: payloads.filter { $0.subjectID != nil }) {
            $0.subjectID ?? ""
        }
        var assessments: [AIAssessment] = []
        var failures: [String: AIResponseFailure] = [:]
        for subject in subjects {
            guard let candidates = candidatesByID[subject.subjectID] else { continue }
            switch firstValid(candidates, for: subject, model: model) {
            case .success(let assessment): assessments.append(assessment)
            case .failure(let reason): failures[subject.subjectID] = reason
            }
        }
        return AIAssessmentBatch(assessments: assessments, failures: failures)
    }

    /// candidates 非空；全部不合格时返回第一条的原因。
    private func firstValid(
        _ candidates: [SubmitAssessmentsArguments.AssessmentPayload],
        for subject: AIAssessmentSubject,
        model: String
    ) -> Result<AIAssessment, AIResponseFailure> {
        var firstFailure: AIResponseFailure?
        for payload in candidates {
            let result = makeAssessment(payload, for: subject, model: model)
            if case .success = result { return result }
            if case .failure(let reason) = result, firstFailure == nil { firstFailure = reason }
        }
        return .failure(firstFailure ?? .malformedPayload)
    }

    private func makeAssessment(
        _ payload: SubmitAssessmentsArguments.AssessmentPayload,
        for subject: AIAssessmentSubject,
        model: String
    ) -> Result<AIAssessment, AIResponseFailure> {
        guard let risk = payload.risk.flatMap(AIRiskLevel.init(rawValue:)) else {
            return .failure(.invalidValue(field: "risk"))
        }
        guard let recommendation = payload.recommendation.flatMap(AIRecommendation.init(rawValue:)) else {
            return .failure(.invalidValue(field: "recommendation"))
        }
        guard let confidence = payload.confidence.flatMap(AIConfidence.init(rawValue:)) else {
            return .failure(.invalidValue(field: "confidence"))
        }
        do {
            return .success(try AIAssessment(
                subjectID: subject.subjectID,
                fingerprint: subject.fingerprint,
                summary: payload.summary ?? "",
                explanation: payload.explanation ?? "",
                risk: risk,
                recommendation: recommendation,
                confidence: confidence,
                evidence: payload.evidence ?? [],
                model: model,
                assessedAt: now()
            ))
        } catch let error as AssessmentValidationError {
            return .failure(.from(error))
        } catch {
            return .failure(.malformedPayload)
        }
    }

    // MARK: - 日志

    private func logged(_ failure: AIResponseFailure, model: String?, batchSize: Int) -> AIResponseFailure {
        Self.logger.error(
            "AI response rejected: reason=\(failure.logCode, privacy: .public) model=\(model ?? "unknown", privacy: .public) batch=\(batchSize, privacy: .public)"
        )
        return failure
    }

    private func logPartialFailures(_ batch: AIAssessmentBatch, model: String, batchSize: Int) {
        let missing = batchSize - batch.assessments.count - batch.failures.count
        guard !batch.failures.isEmpty || missing > 0 else { return }
        let reasons = Dictionary(grouping: batch.failures.values, by: \.logCode)
            .map { "\($0.key)×\($0.value.count)" }
            .sorted()
            .joined(separator: ",")
        Self.logger.error(
            "AI response partially rejected: model=\(model, privacy: .public) batch=\(batchSize, privacy: .public) ok=\(batch.assessments.count, privacy: .public) invalid=\(batch.failures.count, privacy: .public) missing=\(missing, privacy: .public) reasons=\(reasons, privacy: .public)"
        )
    }
}
