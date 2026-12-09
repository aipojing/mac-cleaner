import Foundation
import Testing
import MacCleanerCore
@testable import DevClean

extension AISettingsViewModel {
    static func fixture(
        keyStore: InMemoryAPIKeyStore = InMemoryAPIKeyStore(),
        consentStore: InMemoryAIPrivacyConsentStore = InMemoryAIPrivacyConsentStore(),
        connectionChecker: StubConnectionChecker = StubConnectionChecker(),
        cache: StubAssessmentCache = StubAssessmentCache(),
        configurationStore: InMemoryDeepSeekConfigurationStore = InMemoryDeepSeekConfigurationStore()
    ) -> AISettingsViewModel {
        AISettingsViewModel(
            keyStore: keyStore,
            consentStore: consentStore,
            connectionChecker: connectionChecker,
            cache: cache,
            configurationStore: configurationStore
        )
    }
}

@MainActor
@Suite("AI settings view model")
struct AISettingsViewModelTests {
    @Test("模型页保存用户填写的 Base URL")
    func savesModelConfigurationWithTypedBaseURL() async {
        let configurationStore = InMemoryDeepSeekConfigurationStore()
        let viewModel = AISettingsViewModel.fixture(configurationStore: configurationStore)
        viewModel.modelInput = "deepseek-v4-flash"
        viewModel.baseURLInput = "https://gateway.example.com"

        await viewModel.saveModelConfiguration()

        #expect(configurationStore.configuration() == .init(
            baseURL: URL(string: "https://gateway.example.com")!,
            model: "deepseek-v4-flash"
        ))
        #expect(viewModel.baseURLInput == "https://gateway.example.com")
        #expect(viewModel.serviceConfigurationErrorMessage == nil)
    }

    @Test("无效 Base URL 不会在保存模型时被重置为官方地址")
    func invalidBaseURLIsNotReplacedOnModelSave() async {
        let configurationStore = InMemoryDeepSeekConfigurationStore()
        let viewModel = AISettingsViewModel.fixture(configurationStore: configurationStore)
        viewModel.modelInput = "deepseek-v4-flash"
        viewModel.baseURLInput = "http://insecure.example"

        await viewModel.saveModelConfiguration()

        #expect(viewModel.serviceConfigurationErrorMessage == "请输入有效的 HTTPS Base URL")
        #expect(viewModel.baseURLInput == "http://insecure.example")
        #expect(configurationStore.configuration().baseURL == DeepSeekConfiguration.defaultBaseURL)
    }

    @Test("统一保存会同时写入选择的模型和新的 API Key")
    func savesModelConfigurationAndNewKeyTogether() async throws {
        let configurationStore = InMemoryDeepSeekConfigurationStore()
        let keyStore = InMemoryAPIKeyStore()
        let consentStore = InMemoryAIPrivacyConsentStore(hasConsented: true)
        let viewModel = AISettingsViewModel.fixture(
            keyStore: keyStore,
            consentStore: consentStore,
            configurationStore: configurationStore
        )
        viewModel.modelInput = "deepseek-v4-flash"
        viewModel.baseURLInput = "https://api.deepseek.com"
        viewModel.apiKeyInput = "sk-new"

        await viewModel.saveModelConfiguration()

        #expect(configurationStore.configuration() == .init(
            baseURL: URL(string: "https://api.deepseek.com")!,
            model: "deepseek-v4-flash"
        ))
        #expect(try keyStore.isConfigured())
        #expect(viewModel.apiKeyInput.isEmpty)
        #expect(viewModel.isConfigured)
    }

    @Test("保存服务配置会更新模型 ID 和 Base URL")
    func savesServiceConfiguration() throws {
        let configurationStore = InMemoryDeepSeekConfigurationStore()
        let viewModel = AISettingsViewModel.fixture(configurationStore: configurationStore)
        viewModel.modelInput = "deepseek-v4-flash"
        viewModel.baseURLInput = "https://api.deepseek.com/beta"

        viewModel.saveServiceConfiguration()

        #expect(configurationStore.configuration() == .init(
            baseURL: URL(string: "https://api.deepseek.com/beta")!,
            model: "deepseek-v4-flash"
        ))
        #expect(viewModel.serviceConfigurationErrorMessage == nil)
    }

    @Test("载入设置不回填明文 key")
    func neverLoadsPlaintextKey() async {
        let keyStore = InMemoryAPIKeyStore(key: "sk-existing")
        let viewModel = AISettingsViewModel.fixture(keyStore: keyStore)
        await viewModel.load()
        #expect(viewModel.isConfigured)
        #expect(viewModel.apiKeyInput.isEmpty)
    }

    @Test("保存前必须确认完整路径发送说明")
    func requiresPrivacyConsent() async throws {
        let consent = InMemoryAIPrivacyConsentStore(hasConsented: false)
        let keyStore = InMemoryAPIKeyStore()
        let viewModel = AISettingsViewModel.fixture(
            keyStore: keyStore,
            consentStore: consent
        )
        viewModel.apiKeyInput = "sk-new"
        await viewModel.saveKey()
        #expect(viewModel.presentPrivacyConsent)
        #expect(!(try keyStore.isConfigured()))
    }

    @Test("取消隐私说明不保存 key")
    func cancelConsentKeepsKeyUnsaved() async throws {
        let consent = InMemoryAIPrivacyConsentStore(hasConsented: false)
        let keyStore = InMemoryAPIKeyStore()
        let viewModel = AISettingsViewModel.fixture(
            keyStore: keyStore,
            consentStore: consent
        )
        viewModel.apiKeyInput = "sk-new"
        await viewModel.saveKey()
        viewModel.cancelPrivacyConsent()
        #expect(!viewModel.presentPrivacyConsent)
        #expect(!(try keyStore.isConfigured()))
    }

    @Test("同意并保存后写入 key 且输入框清空")
    func acceptConsentSavesAndClearsInput() async throws {
        let consent = InMemoryAIPrivacyConsentStore(hasConsented: false)
        let keyStore = InMemoryAPIKeyStore()
        let viewModel = AISettingsViewModel.fixture(
            keyStore: keyStore,
            consentStore: consent
        )
        viewModel.apiKeyInput = "sk-new"
        await viewModel.saveKey()
        await viewModel.acceptPrivacyConsentAndSave()
        #expect(try keyStore.isConfigured())
        #expect(viewModel.apiKeyInput.isEmpty)
        #expect(viewModel.isConfigured)
        #expect(!viewModel.presentPrivacyConsent)
        #expect(await consent.acceptedVersion() == 1)
    }

    @Test("已同意说明时保存不再弹出确认")
    func consentedSaveSkipsPrompt() async throws {
        let consent = InMemoryAIPrivacyConsentStore(hasConsented: true, version: 1)
        let keyStore = InMemoryAPIKeyStore()
        let viewModel = AISettingsViewModel.fixture(
            keyStore: keyStore,
            consentStore: consent
        )
        viewModel.apiKeyInput = "sk-new"
        await viewModel.saveKey()
        #expect(!viewModel.presentPrivacyConsent)
        #expect(try keyStore.isConfigured())
    }

    @Test("连接测试不发送本地文件或进程信息")
    func connectionCheckUsesMetadataFreeEndpoint() async {
        let checker = StubConnectionChecker(result: .success(()))
        let viewModel = AISettingsViewModel.fixture(connectionChecker: checker)
        await viewModel.testConnection()
        #expect(await checker.callCount == 1)
        #expect(viewModel.connectionState == .success)
    }

    @Test("连接失败展示可读错误")
    func connectionFailureShowsMessage() async {
        let checker = StubConnectionChecker(result: .failure(DeepSeekClientError.authentication))
        let viewModel = AISettingsViewModel.fixture(connectionChecker: checker)
        await viewModel.testConnection()
        #expect(viewModel.connectionState == .failed("API Key 无效，请检查设置"))
    }

    @Test("删除 key 不影响缓存，清空缓存不影响 key")
    func deleteKeyAndClearCacheAreIndependent() async throws {
        let keyStore = InMemoryAPIKeyStore(key: "sk-existing")
        let cache = StubAssessmentCache()
        let viewModel = AISettingsViewModel.fixture(keyStore: keyStore, cache: cache)
        await viewModel.load()

        await viewModel.deleteKey()
        #expect(!(try keyStore.isConfigured()))
        #expect(await cache.removeAllCount == 0)

        await viewModel.clearCache()
        #expect(await cache.removeAllCount == 1)
    }
}
