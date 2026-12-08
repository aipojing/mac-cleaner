import Foundation
import Testing
@testable import MacCleanerCore

@Suite("DeepSeek assessment client")
struct DeepSeekAssessmentClientTests {
    @Test("请求使用当前保存的模型 ID 和 Base URL")
    func usesCurrentSavedConfiguration() async throws {
        let suiteName = "DeepSeekAssessmentClientTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let configurationStore = UserDefaultsDeepSeekConfigurationStore(defaults: defaults)
        let transport = MockHTTPTransport(response: .validToolResponse())
        let client = DeepSeekAssessmentClient(
            configurationProvider: configurationStore,
            keyStore: InMemoryAPIKeyStore(key: "sk-secret"),
            transport: transport
        )
        try configurationStore.update(
            model: "deepseek-v4-flash",
            baseURL: "https://api.deepseek.com/beta"
        )

        _ = try await client.assess([.cleanupFixture()])

        let request = try #require(await transport.lastRequest)
        let body = String(decoding: try #require(request.httpBody), as: UTF8.self)
        #expect(request.url?.absoluteString == "https://api.deepseek.com/beta/chat/completions")
        #expect(body.contains("\"model\":\"deepseek-v4-flash\""))
    }

    @Test("请求只发送允许的元数据并强制工具输出")
    func sendsMinimalStructuredRequest() async throws {
        let transport = MockHTTPTransport(response: .validToolResponse())
        let client = DeepSeekAssessmentClient(
            configuration: .init(baseURL: URL(string: "https://api.deepseek.com")!, model: "deepseek-v4-pro"),
            keyStore: InMemoryAPIKeyStore(key: "sk-secret"),
            transport: transport
        )
        _ = try await client.assess([.cleanupFixture()])
        let request = try #require(await transport.lastRequest)
        let body = String(decoding: try #require(request.httpBody), as: UTF8.self)

        #expect(request.url?.absoluteString == "https://api.deepseek.com/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-secret")
        #expect(body.contains("submit_assessments"))
        #expect(body.contains("tool_choice"))
        #expect(body.contains("\"temperature\":0"))
        #expect(body.contains("\"stream\":false"))
        #expect(!body.contains("fileContent"))
        #expect(!body.contains("environment"))
        #expect(!body.contains("fullArguments"))
        #expect(!body.contains("sk-secret"))
    }

    @Test("合法工具响应解析为完整结论")
    func parsesValidResponse() async throws {
        let client = DeepSeekAssessmentClient.fixture(response: .validToolResponse())
        let results = try await client.assess([.cleanupFixture()]).assessments

        #expect(results.count == 1)
        let first = try #require(results.first)
        #expect(first.subjectID == AIAssessmentSubject.cleanupFixture().subjectID)
        #expect(first.fingerprint == AIAssessmentSubject.cleanupFixture().fingerprint)
        #expect(first.risk == .low)
        #expect(first.recommendation == .delete)
        #expect(first.model == "deepseek-v4-pro")
    }

    @Test("进程分析直接判断结束影响而非是否值得保留")
    func processPromptFocusesOnTerminationImpact() async throws {
        let subject = AIAssessmentSubject.processFixture()
        let transport = MockHTTPTransport(
            response: .validToolResponse(
                subjectID: subject.subjectID,
                fingerprint: subject.fingerprint
            )
        )
        let client = DeepSeekAssessmentClient(
            keyStore: InMemoryAPIKeyStore(key: "sk-secret"),
            transport: transport
        )

        _ = try await client.assess([subject])

        let request = try #require(await transport.lastRequest)
        let body = String(decoding: try #require(request.httpBody), as: UTF8.self)
        #expect(body.contains("核心问题是现在结束它会有什么影响"))
        #expect(body.contains("recommendation=delete 表示可以结束"))
        #expect(body.contains("不要因为进程属于正常应用就默认返回 keep"))
        #expect(body.contains("网页重载、任务中断或未保存状态"))
    }

    @Test(arguments: [401, 403])
    func mapsAuthenticationFailures(status: Int) async {
        let client = DeepSeekAssessmentClient.fixture(status: status)
        await #expect(throws: DeepSeekClientError.authentication) {
            try await client.assess([.cleanupFixture()])
        }
    }

    @Test("429 映射为限流并携带 Retry-After")
    func mapsRateLimit() async {
        let client = DeepSeekAssessmentClient.fixture(status: 429, headers: ["Retry-After": "2"])
        await #expect(throws: DeepSeekClientError.rateLimited(retryAfter: 2)) {
            try await client.assess([.cleanupFixture()])
        }
    }

    @Test("5xx 映射为服务不可用")
    func mapsServerFailures() async {
        let client = DeepSeekAssessmentClient.fixture(status: 500)
        await #expect(throws: DeepSeekClientError.serviceUnavailable) {
            try await client.assess([.cleanupFixture()])
        }
    }

    @Test("其他非 2xx 映射为 httpStatus")
    func mapsOtherStatuses() async {
        let client = DeepSeekAssessmentClient.fixture(status: 418)
        await #expect(throws: DeepSeekClientError.httpStatus(418)) {
            try await client.assess([.cleanupFixture()])
        }
    }

    @Test("非法枚举只让该条失败并给出字段原因")
    func invalidEnumFailsOnlyThatSubject() async throws {
        let client = DeepSeekAssessmentClient.fixture(response: .invalidRiskResponse())
        let batch = try await client.assess([.cleanupFixture()])
        #expect(batch.assessments.isEmpty)
        #expect(batch.failures == [AIAssessmentSubject.cleanupFixture().subjectID: .invalidValue(field: "risk")])
    }

    @Test("缺失条目既无结论也无失败原因，由协调器标记缺项")
    func missingSubjectIsLeftForCoordinator() async throws {
        let client = DeepSeekAssessmentClient.fixture(response: .missingSubjectResponse())
        let batch = try await client.assess([.cleanupFixture()])
        #expect(batch.assessments.isEmpty)
        #expect(batch.failures.isEmpty)
    }

    @Test("多余的未知 subject 被忽略，已知 subject 照常成功")
    func extraSubjectsAreIgnored() async throws {
        let client = DeepSeekAssessmentClient.fixture(response: .extraSubjectResponse())
        let batch = try await client.assess([.cleanupFixture()])
        #expect(batch.assessments.map(\.subjectID) == [AIAssessmentSubject.cleanupFixture().subjectID])
        #expect(batch.failures.isEmpty)
    }

    @Test("重复 subject 取第一条合格的")
    func duplicateSubjectUsesFirstValidEntry() async throws {
        let subject = AIAssessmentSubject.cleanupFixture()
        var invalid = MockHTTPResponse.validPayload()
        invalid["confidence"] = "certain"
        var second = MockHTTPResponse.validPayload()
        second["summary"] = "第二条"
        var third = MockHTTPResponse.validPayload()
        third["summary"] = "第三条"
        let client = DeepSeekAssessmentClient.fixture(
            response: .toolResponse(payloads: [invalid, second, third])
        )
        let batch = try await client.assess([subject])
        #expect(batch.assessments.map(\.summary) == ["第二条"])
        #expect(batch.failures.isEmpty)
    }

    @Test("重复 subject 全部不合格时报告第一条的原因")
    func duplicateSubjectAllInvalidReportsFirstReason() async throws {
        var badRisk = MockHTTPResponse.validPayload()
        badRisk["risk"] = "extreme"
        var badSummary = MockHTTPResponse.validPayload()
        badSummary["summary"] = ""
        let client = DeepSeekAssessmentClient.fixture(
            response: .toolResponse(payloads: [badRisk, badSummary])
        )
        let batch = try await client.assess([.cleanupFixture()])
        #expect(batch.assessments.isEmpty)
        #expect(batch.failures.values.first == .invalidValue(field: "risk"))
    }

    @Test("fingerprint 错误或缺失仍然成功，结果使用本地 fingerprint", arguments: [
        MockHTTPResponse.wrongFingerprintResponse(),
        MockHTTPResponse.missingFingerprintResponse(),
    ])
    func fingerprintComesFromLocalSubject(response: MockHTTPResponse) async throws {
        let subject = AIAssessmentSubject.cleanupFixture()
        let client = DeepSeekAssessmentClient.fixture(response: response)
        let batch = try await client.assess([subject])
        #expect(batch.failures.isEmpty)
        #expect(batch.assessments.map(\.fingerprint) == [subject.fingerprint])
    }

    @Test("文本字段不合格只让该条失败，其他条目成功")
    func invalidTextFailsOnlyThatSubject() async throws {
        let first = AIAssessmentSubject.cleanupFixture(id: "cleanup:first")
        let second = AIAssessmentSubject.cleanupFixture(
            id: "cleanup:second",
            fingerprint: String(repeating: "d", count: 64)
        )
        var longSummary = MockHTTPResponse.validPayload(subjectID: first.subjectID)
        longSummary["summary"] = String(repeating: "长", count: 81)
        var noEvidence = MockHTTPResponse.validPayload(subjectID: second.subjectID)
        noEvidence.removeValue(forKey: "evidence")
        let ok = AIAssessmentSubject.cleanupFixture(id: "cleanup:ok")
        let client = DeepSeekAssessmentClient.fixture(response: .toolResponse(payloads: [
            longSummary, noEvidence, MockHTTPResponse.validPayload(subjectID: ok.subjectID),
        ]))
        let batch = try await client.assess([first, second, ok])
        #expect(batch.assessments.map(\.subjectID) == [ok.subjectID])
        #expect(batch.failures == [
            first.subjectID: .invalidText(field: "summary"),
            second.subjectID: .invalidText(field: "evidence"),
        ])
    }

    @Test("结构层面的失败整批抛出各自原因", arguments: [
        (MockHTTPResponse.plainTextResponse(), AIResponseFailure.missingToolCall),
        (MockHTTPResponse.malformedArgumentsResponse(), AIResponseFailure.malformedPayload),
        (MockHTTPResponse.malformedArgumentsResponse(finishReason: "length"), AIResponseFailure.truncated),
        (MockHTTPResponse.toolResponse(payloads: [MockHTTPResponse.validPayload()], finishReason: "length"),
         AIResponseFailure.truncated),
        (MockHTTPResponse.nonJSONBodyResponse(), AIResponseFailure.malformedPayload),
    ])
    func structuralFailuresFailWholeBatch(response: MockHTTPResponse, expected: AIResponseFailure) async {
        let client = DeepSeekAssessmentClient.fixture(response: response)
        await #expect(throws: expected) {
            try await client.assess([.cleanupFixture()])
        }
    }

    @Test("工具 schema 不再要求模型回传 fingerprint")
    func schemaDoesNotRequireFingerprint() throws {
        let parameters = DeepSeekRequestSchema.toolParameters
        let assessments = try #require((parameters["properties"] as? [String: Any])?["assessments"] as? [String: Any])
        let items = try #require(assessments["items"] as? [String: Any])
        let required = try #require(items["required"] as? [String])
        #expect(!required.contains("fingerprint"))
        #expect(required.contains("subject_id"))
    }

    // MARK: - 连接检查

    @Test("连接检查只发送凭据，不携带本地数据")
    func connectionCheckSendsNoLocalData() async throws {
        let transport = MockHTTPTransport(status: 200)
        let client = DeepSeekAssessmentClient(
            configuration: DeepSeekConfiguration(),
            keyStore: InMemoryAPIKeyStore(key: "sk-secret"),
            transport: transport
        )

        try await client.checkConnection()

        let request = try #require(await transport.lastRequest)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.absoluteString == "https://api.deepseek.com/models")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-secret")
        #expect(request.httpBody == nil, "连接检查不得携带 body")
    }

    @Test("连接检查沿用统一错误映射")
    func connectionCheckMapsErrors() async {
        let unauthorized = DeepSeekAssessmentClient.fixture(status: 401)
        await #expect(throws: DeepSeekClientError.authentication) {
            try await unauthorized.checkConnection()
        }

        let limited = DeepSeekAssessmentClient.fixture(status: 429, headers: ["Retry-After": "5"])
        await #expect(throws: DeepSeekClientError.rateLimited(retryAfter: 5)) {
            try await limited.checkConnection()
        }

        let down = DeepSeekAssessmentClient.fixture(status: 503)
        await #expect(throws: DeepSeekClientError.serviceUnavailable) {
            try await down.checkConnection()
        }
    }
}


@Suite("DeepSeek 工具调用配置")
struct DeepSeekToolCallConfigurationTests {
    @Test("默认基础地址使用公开 Chat API")
    func defaultBaseURLUsesPublicChatAPI() {
        #expect(DeepSeekConfiguration.defaultBaseURL.absoluteString == "https://api.deepseek.com")
    }

    @Test("工具 schema 不含服务端方言约束关键字")
    func schemaAvoidsServiceSpecificConstraints() {
        let data = try! JSONSerialization.data(withJSONObject: DeepSeekRequestSchema.toolParameters)
        let json = String(decoding: data, as: UTF8.self)
        for key in ["minLength", "maxLength", "minItems", "maxItems"] {
            #expect(!json.contains("\"\(key)\""), "工具 schema 不得包含 \(key)")
        }
        // 每个 object 均禁止额外字段，便于本地严格校验返回结果。
        #expect(json.contains("\"additionalProperties\":false"))
    }
}

extension DeepSeekToolCallConfigurationTests {
    @Test("默认请求使用公开地址且不启用 strict Beta 模式")
    func defaultRequestUsesPublicEndpointWithoutStrictMode() async throws {
        let transport = MockHTTPTransport(response: .validToolResponse())
        let client = DeepSeekAssessmentClient(
            configuration: DeepSeekConfiguration(),
            keyStore: InMemoryAPIKeyStore(key: "sk-secret"),
            transport: transport
        )

        _ = try await client.assess([.cleanupFixture()])

        let request = try #require(await transport.lastRequest)
        let body = String(decoding: try #require(request.httpBody), as: UTF8.self)
        #expect(request.url?.absoluteString == "https://api.deepseek.com/chat/completions")
        #expect(!body.contains("\"strict\":true"))
    }

    @Test("请求显式关闭 thinking（V4 默认开启，与强制 tool_choice 冲突）")
    func requestDisablesThinking() async throws {
        let transport = MockHTTPTransport(response: .validToolResponse())
        let client = DeepSeekAssessmentClient(
            configuration: DeepSeekConfiguration(),
            keyStore: InMemoryAPIKeyStore(key: "sk-secret"),
            transport: transport
        )
        _ = try await client.assess([.cleanupFixture()])
        let request = try #require(await transport.lastRequest)
        let body = String(decoding: try #require(request.httpBody), as: UTF8.self)

        #expect(body.contains("\"thinking\""), "必须显式设置 thinking 参数")
        #expect(body.contains("\"disabled\""), "thinking 必须显式 disabled")
    }
}
