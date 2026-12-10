import Foundation
import MacCleanerCore

/// App 层 AI 服务边界：只暴露状态查询、显式分析和取消。
/// `state`/`states` 只读 API Key 配置状态与本地缓存，不触发网络请求；
/// `analyze` 必须由用户显式动作触发。
protocol AIAnalysisServing: Sendable {
    func state(for subject: AIAssessmentSubject) async throws -> AIAssessmentState
    func states(for subjects: [AIAssessmentSubject]) async -> [String: AIAssessmentState]
    @discardableResult
    func analyze(
        _ subjects: [AIAssessmentSubject],
        forceRefresh: Bool,
        caller: String
    ) async -> [String: AIAssessmentState]
    func cancelCurrentAnalysis(caller: String) async
}

extension AIAnalysisCoordinator: AIAnalysisServing {}

/// 设置页依赖的缓存统计/清空边界。只暴露统计和清空，
/// 不暴露单条结论内容。
protocol AIAssessmentCacheStatsProviding: Sendable {
    func stats() async throws -> AIAssessmentCache.Stats
    func removeAll() async throws
}

extension AIAssessmentCache: AIAssessmentCacheStatsProviding {}

/// 唯一 App 组合根：生产环境只创建一次，通过构造参数传给
/// 需要 AI 的 view model；Preview 和测试传入内存 doubles。
@MainActor
final class AppEnvironment {
    let aiService: any AIAnalysisServing
    let subjectFactory: AIAssessmentSubjectFactory
    let apiKeyStore: any APIKeyManaging
    let privacyConsentStore: any AIPrivacyConsentStoring
    let connectionChecker: any DeepSeekConnectionChecking
    let assessmentCache: any AIAssessmentCacheStatsProviding
    let deepSeekConfigurationStore: any DeepSeekConfigurationManaging

    /// AI 设置 VM 全局只创建一次：SettingsView body 重算时不得重建，
    /// 否则正在输入的 API Key、连接状态、隐私弹窗状态全部丢失。
    lazy var aiSettingsViewModel = AISettingsViewModel(
        keyStore: apiKeyStore,
        consentStore: privacyConsentStore,
        connectionChecker: connectionChecker,
        cache: assessmentCache,
        configurationStore: deepSeekConfigurationStore
    )

    init(
        aiService: any AIAnalysisServing,
        subjectFactory: AIAssessmentSubjectFactory = AIAssessmentSubjectFactory(),
        apiKeyStore: any APIKeyManaging,
        privacyConsentStore: any AIPrivacyConsentStoring,
        connectionChecker: any DeepSeekConnectionChecking,
        assessmentCache: any AIAssessmentCacheStatsProviding,
        deepSeekConfigurationStore: any DeepSeekConfigurationManaging
    ) {
        self.aiService = aiService
        self.subjectFactory = subjectFactory
        self.apiKeyStore = apiKeyStore
        self.privacyConsentStore = privacyConsentStore
        self.connectionChecker = connectionChecker
        self.assessmentCache = assessmentCache
        self.deepSeekConfigurationStore = deepSeekConfigurationStore
    }

    static func production() -> AppEnvironment {
        let keyStore = KeychainAPIKeyStore()
        APIKeyLegacyMigration.migrate(into: keyStore)
        let configurationStore = UserDefaultsDeepSeekConfigurationStore()
        let cache = AIAssessmentCache()
        let client = DeepSeekAssessmentClient(
            configurationProvider: configurationStore,
            keyStore: keyStore,
            transport: URLSessionHTTPTransport()
        )
        return AppEnvironment(
            aiService: AIAnalysisCoordinator(
                provider: client,
                cache: cache,
                keyManager: keyStore
            ),
            apiKeyStore: keyStore,
            privacyConsentStore: UserDefaultsAIPrivacyConsentStore(),
            connectionChecker: client,
            assessmentCache: cache,
            deepSeekConfigurationStore: configurationStore
        )
    }
}
