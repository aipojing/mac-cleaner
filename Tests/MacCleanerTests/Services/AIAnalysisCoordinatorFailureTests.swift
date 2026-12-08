import Foundation
import Testing
@testable import MacCleanerCore

@Suite("AI analysis coordinator 逐条失败与原因提示")
struct AIAnalysisCoordinatorFailureTests {
    private func makeCoordinator(
        provider: RecordingAssessmentProvider,
        cache: AIAssessmentCache
    ) -> AIAnalysisCoordinator {
        AIAnalysisCoordinator(
            provider: provider,
            cache: cache,
            retryClock: ImmediateRetryClock(),
            keyManager: InMemoryAPIKeyStore(key: "sk-test")
        )
    }

    private func temporaryCache() -> AIAssessmentCache {
        AIAssessmentCache(fileURL: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("mc-ai-coordinator-failure-\(UUID().uuidString).json"))
    }

    private func subjects() -> [AIAssessmentSubject] {
        ["a", "b", "c"].map { letter in
            .cleanupFixture(id: "cleanup:\(letter)", fingerprint: String(repeating: letter, count: 64))
        }
    }

    @Test("一批 3 条其中 1 条枚举越界：另 2 条成功写缓存，坏的那条提示对应原因且保留旧缓存")
    func oneInvalidEntryDoesNotFailWholeBatch() async throws {
        let batch = subjects()
        let bad = batch[1]
        let cache = temporaryCache()
        let cached = try AIAssessment.fixture(
            subjectID: bad.subjectID, fingerprint: bad.fingerprint, summary: "cached"
        )
        try await cache.put(cached)
        let provider = RecordingAssessmentProvider(
            failures: [bad.subjectID: .invalidValue(field: "risk")]
        )
        let coordinator = makeCoordinator(provider: provider, cache: cache)

        let states = await coordinator.analyze(batch, forceRefresh: true)

        for good in [batch[0], batch[2]] {
            guard case .fresh(let assessment)? = states[good.subjectID] else {
                Issue.record("\(good.subjectID) 应为 fresh")
                continue
            }
            #expect(try await cache.lookup(fingerprint: good.fingerprint) == assessment)
        }
        #expect(states[bad.subjectID] == .failed(
            message: "AI 返回了无法识别的结论，请重试",
            previous: cached
        ))
        #expect(try await cache.lookup(fingerprint: bad.fingerprint) == cached)
        #expect(await provider.callCount == 1)
    }

    @Test("缺少的条目提示“AI 响应缺少该对象”")
    func missingEntryUsesExistingMessage() async {
        let batch = subjects()
        let provider = RecordingAssessmentProvider(results: [])
        let coordinator = makeCoordinator(provider: provider, cache: temporaryCache())

        let states = await coordinator.analyze(batch, forceRefresh: true)

        for subject in batch {
            #expect(states[subject.subjectID] == .failed(message: "AI 响应缺少该对象", previous: nil))
        }
    }

    @Test("整批结构失败按原因给出不同提示且不重试", arguments: [
        (AIResponseFailure.missingToolCall, "AI 未按要求的格式返回，请重试"),
        (AIResponseFailure.malformedPayload, "AI 返回内容不完整，请重试"),
        (AIResponseFailure.truncated, "AI 返回内容不完整，请重试"),
        (AIResponseFailure.invalidValue(field: "risk"), "AI 返回了无法识别的结论，请重试"),
        (AIResponseFailure.invalidText(field: "summary"), "AI 返回的说明不符合要求，请重试"),
    ])
    func structuralFailureMessages(failure: AIResponseFailure, message: String) async {
        let provider = RecordingAssessmentProvider(error: failure)
        let coordinator = makeCoordinator(provider: provider, cache: temporaryCache())
        let subject = AIAssessmentSubject.cleanupFixture()

        let states = await coordinator.analyze([subject], forceRefresh: true)

        #expect(states[subject.subjectID] == .failed(message: message, previous: nil))
        #expect(await provider.callCount == 1)
    }

    @Test("非 HTTP 响应与未知错误各有提示")
    func otherErrorMessages() async {
        let subject = AIAssessmentSubject.cleanupFixture()
        let invalid = makeCoordinator(
            provider: RecordingAssessmentProvider(error: DeepSeekClientError.invalidResponse),
            cache: temporaryCache()
        )
        #expect(await invalid.analyze([subject], forceRefresh: true)[subject.subjectID]
            == .failed(message: "AI 服务返回了无法识别的响应，请重试", previous: nil))

        let unknown = makeCoordinator(
            provider: RecordingAssessmentProvider(error: TestError.offline),
            cache: temporaryCache()
        )
        #expect(await unknown.analyze([subject], forceRefresh: true)[subject.subjectID]
            == .failed(message: "AI 分析失败，请重试", previous: nil))
    }
}
