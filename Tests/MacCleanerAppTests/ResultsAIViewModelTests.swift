import Foundation
import Testing
import MacCleanerCore
@testable import DevClean

extension AIAssessment {
    static func fixture(
        subjectID: String = "cleanup:fixture",
        fingerprint: String = String(repeating: "a", count: 64),
        summary: String = "缓存目录",
        explanation: String = "应用生成的缓存数据，删除后应用会按需重建。",
        risk: AIRiskLevel = .low,
        recommendation: AIRecommendation = .delete,
        confidence: AIConfidence = .medium,
        evidence: [String] = ["位于 Library/Caches 下"],
        model: String = "deepseek-v4-pro",
        assessedAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) throws -> AIAssessment {
        try AIAssessment(
            subjectID: subjectID,
            fingerprint: fingerprint,
            summary: summary,
            explanation: explanation,
            risk: risk,
            recommendation: recommendation,
            confidence: confidence,
            evidence: evidence,
            model: model,
            assessedAt: assessedAt
        )
    }
}

extension CleanableItem {
    static func appFixture(
        path: String = "/tmp/cache-a",
        displayName: String = "缓存 A",
        size: Int64 = 1_024,
        category: ModuleIdentifier = .developerCaches,
        subcategory: String? = "npm",
        evidenceTags: [String] = ["cache", "developer-tool", "npm"],
        fileIdentity: FileIdentity? = FileIdentity(device: 1, inode: 1, kind: .directory)
    ) -> CleanableItem {
        CleanableItem(
            path: path,
            displayName: displayName,
            size: size,
            category: category,
            subcategory: subcategory,
            evidenceTags: evidenceTags,
            fileIdentity: fileIdentity
        )
    }
}

extension ResultsViewModel {
    /// 测试夹具：两个清理项，可预制缓存结论。
    static func fixture(
        aiService: RecordingAIService,
        cached: AIAssessment? = nil
    ) async -> ResultsViewModel {
        let items = [
            CleanableItem.appFixture(),
            CleanableItem.appFixture(
                path: "/tmp/cache-b",
                displayName: "缓存 B",
                fileIdentity: FileIdentity(device: 1, inode: 2, kind: .directory)
            ),
        ]
        let results = [ScanResult(module: .developerCaches, items: items)]
        if let cached, let first = items.first,
           let subject = try? AIAssessmentSubjectFactory().cleanupSubject(for: first) {
            await aiService.setState(.cached(cached), for: subject.subjectID)
        }
        return ResultsViewModel(results: results, aiService: aiService)
    }
}

@MainActor
@Suite("Results AI view model")
struct ResultsAIViewModelTests {
    @Test("初始化只读缓存，不调用分析")
    func initializationReadsCacheOnly() async {
        let ai = RecordingAIService(states: ["item-1": .notAnalyzed])
        let viewModel = await ResultsViewModel.fixture(aiService: ai)
        await viewModel.loadCachedAssessments()
        #expect(await ai.stateLookupCount == 1)
        #expect(await ai.analysisCallCount == 0)
        #expect(viewModel.selectedItemIDs.isEmpty)
        #expect(viewModel.assessmentStates.count == 2)
    }

    @Test("缓存命中直接展示，不联网")
    func cacheHitDisplaysWithoutNetwork() async throws {
        let cached = try AIAssessment.fixture(summary: "旧结果")
        let ai = RecordingAIService()
        let viewModel = await ResultsViewModel.fixture(aiService: ai, cached: cached)
        await viewModel.loadCachedAssessments()
        #expect(await ai.analysisCallCount == 0)
        let state = viewModel.assessmentStates[viewModel.allItems[0].id]
        #expect(state?.assessment == cached)
    }

    @Test("缓存缺失只有用户点击后请求")
    func missingRequiresExplicitClick() async {
        let ai = RecordingAIService(states: ["item-1": .notAnalyzed])
        let viewModel = await ResultsViewModel.fixture(aiService: ai)
        await viewModel.loadCachedAssessments()
        #expect(await ai.analysisCallCount == 0)
        await viewModel.analyzeItem(viewModel.allItems[0])
        #expect(await ai.analysisCallCount == 1)
        #expect(await ai.lastForceRefresh == false)
    }

    @Test("AI 建议删除也不改变选择")
    func assessmentNeverSelectsItem() async throws {
        let ai = RecordingAIService(result: try AIAssessment.fixture(recommendation: .delete))
        let viewModel = await ResultsViewModel.fixture(aiService: ai)
        await viewModel.analyzeItem(viewModel.allItems[0])
        #expect(viewModel.selectedItemIDs.isEmpty)
    }

    @Test("批量分析只请求未分析项")
    func batchAnalyzesOnlyMissing() async throws {
        let cached = try AIAssessment.fixture(summary: "旧结果")
        let ai = RecordingAIService(result: try AIAssessment.fixture())
        let viewModel = await ResultsViewModel.fixture(aiService: ai, cached: cached)
        await viewModel.loadCachedAssessments()
        #expect(viewModel.unanalyzedCount == 1)
        await viewModel.analyzeMissingItems()
        #expect(await ai.analysisCallCount == 1)
        let analyzedIDs = await ai.analyzedSubjectIDs.flatMap { $0 }
        #expect(analyzedIDs.count == 1)
        #expect(viewModel.selectedItemIDs.isEmpty)
    }

    @Test("批量分析每次最多提交十项，其余条目保持可单独分析")
    func batchAnalysisOnlySubmitsNextTenItems() async throws {
        let items = (0..<12).map { index in
            CleanableItem.appFixture(
                path: "/tmp/cache-\(index)",
                displayName: "缓存 \(index)",
                fileIdentity: FileIdentity(
                    device: 1,
                    inode: UInt64(index + 1),
                    kind: .directory
                )
            )
        }
        let ai = RecordingAIService(result: try AIAssessment.fixture())
        let viewModel = ResultsViewModel(
            results: [ScanResult(module: .developerCaches, items: items)],
            aiService: ai
        )
        await viewModel.loadCachedAssessments()

        #expect(viewModel.nextAnalysisBatchCount == 10)
        await viewModel.analyzeMissingItems()

        let analyzedIDs = await ai.analyzedSubjectIDs.flatMap { $0 }
        #expect(analyzedIDs.count == 10)
        #expect(viewModel.unanalyzedCount == 2)
        #expect(viewModel.nextAnalysisBatchCount == 2)
        #expect(viewModel.assessmentStates[items[10].id] == .notAnalyzed)
        #expect(viewModel.assessmentStates[items[11].id] == .notAnalyzed)
    }

    @Test("重查失败保留旧卡片")
    func failedRefreshKeepsPreviousAssessment() async throws {
        let cached = try AIAssessment.fixture(summary: "旧结果")
        let ai = RecordingAIService(refreshError: TestDoubleError.offline)
        let viewModel = await ResultsViewModel.fixture(aiService: ai, cached: cached)
        await viewModel.loadCachedAssessments()
        await viewModel.reanalyzeItem(viewModel.allItems[0])
        #expect(await ai.lastForceRefresh == true)
        #expect(viewModel.assessmentStates[viewModel.allItems[0].id]?.assessment == cached)
    }

    @Test("取消分析调用服务并让单条加载状态立即回落")
    func cancelStopsAnalysisAndResetsSingleLoadingState() async {
        let ai = RecordingAIService()
        let viewModel = await ResultsViewModel.fixture(aiService: ai)
        let item = viewModel.allItems[0]
        viewModel.assessmentStates[item.id] = .loading(previous: nil)

        await viewModel.cancelAIAnalysis()

        #expect(await ai.cancelCallCount == 1)
        #expect(viewModel.assessmentStates[item.id] == .notAnalyzed)
    }
}

@MainActor
@Suite("Results bulk selection")
struct ResultsBulkSelectionTests {
    @Test("模块与全局批量选择排除非明确归属应用缓存但保留逐项选择")
    func bulkSelectionExcludesUnownedApplicationCaches() {
        let installed = CleanableItem.appFixture(
            path: "/tmp/installed",
            category: .applicationCaches,
            evidenceTags: ["application-cache", "installed-application"],
            fileIdentity: FileIdentity(device: 1, inode: 11, kind: .directory)
        )
        let unknown = CleanableItem.appFixture(
            path: "/tmp/unknown",
            category: .applicationCaches,
            evidenceTags: ["application-cache", "unknown"],
            fileIdentity: FileIdentity(device: 1, inode: 12, kind: .directory)
        )
        let systemManaged = CleanableItem.appFixture(
            path: "/tmp/system",
            category: .applicationCaches,
            evidenceTags: ["application-cache", "system-managed"],
            fileIdentity: FileIdentity(device: 1, inode: 13, kind: .directory)
        )
        let shared = CleanableItem.appFixture(
            path: "/tmp/shared",
            category: .applicationCaches,
            evidenceTags: ["application-cache", "shared-association"],
            fileIdentity: FileIdentity(device: 1, inode: 14, kind: .directory)
        )
        let developer = CleanableItem.appFixture(
            path: "/tmp/developer",
            category: .developerCaches,
            evidenceTags: ["cache", "developer-tool"],
            fileIdentity: FileIdentity(device: 1, inode: 15, kind: .directory)
        )
        let viewModel = ResultsViewModel(
            results: [
                ScanResult(
                    module: .applicationCaches,
                    items: [installed, unknown, systemManaged, shared]
                ),
                ScanResult(module: .developerCaches, items: [developer]),
            ],
            aiService: RecordingAIService()
        )

        viewModel.selectAllEligible()
        #expect(viewModel.selectedItemIDs == Set([installed.id, developer.id]))
        #expect(viewModel.hasBulkEligibleItems(for: .applicationCaches))
        #expect(viewModel.allBulkEligibleSelected(for: .applicationCaches))

        viewModel.deselectAll()
        #expect(!viewModel.allBulkEligibleSelected(for: .applicationCaches))
        viewModel.toggleModule(.applicationCaches)
        #expect(viewModel.selectedItemIDs == Set([installed.id]))
        #expect(viewModel.allBulkEligibleSelected(for: .applicationCaches))

        viewModel.toggleItem(unknown)
        #expect(viewModel.selectedItemIDs == Set([installed.id, unknown.id]))
        #expect(viewModel.allBulkEligibleSelected(for: .applicationCaches))

        viewModel.toggleModule(.applicationCaches)
        #expect(viewModel.selectedItemIDs == Set([unknown.id]))
        #expect(!viewModel.allBulkEligibleSelected(for: .applicationCaches))
    }

    @Test("模块没有批量资格项时按钮状态禁用且点击无动作")
    func moduleWithoutBulkEligibleItemsCannotToggle() {
        let unknown = CleanableItem.appFixture(
            path: "/tmp/unknown-only",
            category: .applicationCaches,
            evidenceTags: ["application-cache", "unknown"],
            fileIdentity: FileIdentity(device: 1, inode: 21, kind: .directory)
        )
        let systemManaged = CleanableItem.appFixture(
            path: "/tmp/system-only",
            category: .applicationCaches,
            evidenceTags: ["application-cache", "system-managed"],
            fileIdentity: FileIdentity(device: 1, inode: 22, kind: .directory)
        )
        let viewModel = ResultsViewModel(
            results: [ScanResult(
                module: .applicationCaches,
                items: [unknown, systemManaged]
            )],
            aiService: RecordingAIService()
        )

        #expect(!viewModel.hasBulkEligibleItems(for: .applicationCaches))
        #expect(!viewModel.allBulkEligibleSelected(for: .applicationCaches))
        viewModel.toggleModule(.applicationCaches)
        #expect(viewModel.selectedItemIDs.isEmpty)

        viewModel.toggleItem(unknown)
        viewModel.toggleModule(.applicationCaches)
        #expect(viewModel.selectedItemIDs == Set([unknown.id]))
    }

    @Test("未搜索时全选仍选中全部可批量项")
    func selectAllWithoutSearchSelectsEveryBulkEligibleItem() {
        let viewModel = bulkSelectionViewModel()
        #expect(viewModel.selectAllButtonTitle == "全选可清理项")
        viewModel.selectAllEligible()
        #expect(viewModel.selectedItemIDs.count == 10)
    }

    @Test("搜索后全选和模块全选只作用于可见的可批量项")
    func selectAllDuringSearchSelectsOnlyVisibleItems() async {
        let viewModel = bulkSelectionViewModel()
        viewModel.searchText = "visible"
        await viewModel.updateSearchResultsImmediatelyForTesting()
        #expect(viewModel.visibleItems.count == 3)
        #expect(viewModel.selectAllButtonTitle == "全选当前结果（3）")

        viewModel.selectAllEligible()
        #expect(viewModel.selectedItemIDs.count == 3)
        #expect(Set(viewModel.visibleItems.map(\.id)) == viewModel.selectedItemIDs)

        viewModel.deselectAll()
        viewModel.toggleModule(.developerCaches)
        #expect(viewModel.selectedItemIDs.count == 3)
    }

    @Test("搜索状态下取消全选只取消可见项")
    func deselectAllDuringSearchKeepsHiddenSelection() async {
        let viewModel = bulkSelectionViewModel()
        viewModel.selectAllEligible()
        #expect(viewModel.selectedItemIDs.count == 10)

        viewModel.searchText = "visible"
        await viewModel.updateSearchResultsImmediatelyForTesting()
        let visibleIDs = Set(viewModel.visibleItems.map(\.id))
        #expect(visibleIDs.count == 3)

        viewModel.toggleModule(.developerCaches)
        #expect(viewModel.selectedItemIDs.count == 7)
        #expect(viewModel.selectedItemIDs.isDisjoint(with: visibleIDs))

        viewModel.toggleModule(.developerCaches)
        viewModel.deselectAll()
        #expect(viewModel.selectedItemIDs.count == 7)
        #expect(viewModel.selectedItemIDs.isDisjoint(with: visibleIDs))
    }

    private func bulkSelectionViewModel() -> ResultsViewModel {
        let items = (1...10).map { index in
            let name = index <= 3 ? "visible-\(index)" : "other-\(index)"
            return CleanableItem(
                path: "/tmp/\(name)",
                displayName: name,
                size: 100,
                category: .developerCaches,
                evidenceTags: ["cache"],
                fileIdentity: FileIdentity(device: 1, inode: UInt64(index), kind: .directory)
            )
        }
        return ResultsViewModel(
            results: [ScanResult(module: .developerCaches, items: items)],
            aiService: RecordingAIService()
        )
    }
}
