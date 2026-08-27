import Testing
import Foundation
@testable import MacCleanerCore

extension SearchDocument {
    /// 测试构造：默认路径不含查询词，各字段独立指定。
    static func fixture(
        id: String,
        basename: String? = nil,
        path: String? = nil,
        tags: [String] = [],
        bundleIdentifier: String? = nil,
        aiText: String? = nil,
        module: ModuleIdentifier? = nil,
        allocatedSize: Int64 = 0,
        risk: AIRiskLevel? = nil,
        recommendation: AIRecommendation? = nil,
        confidence: AIConfidence? = nil,
        assessmentStatus: AssessmentStatus = .notAnalyzed
    ) -> SearchDocument {
        SearchDocument(
            id: id,
            basename: basename ?? id,
            path: path ?? "/tmp/\(id)",
            tags: tags,
            bundleIdentifier: bundleIdentifier,
            aiText: aiText,
            module: module,
            allocatedSize: allocatedSize,
            risk: risk,
            recommendation: recommendation,
            confidence: confidence,
            assessmentStatus: assessmentStatus
        )
    }
}

@Suite("Result search engine")
struct ResultSearchEngineTests {
    @Test("basename 精确匹配排在路径和 AI 文本匹配之前")
    func appliesFieldWeights() {
        let engine = ResultSearchEngine(documents: [
            .fixture(id: "exact", basename: "npm"),
            .fixture(id: "path", path: "/Caches/npm/data"),
            .fixture(id: "ai", aiText: "npm 缓存"),
        ])
        #expect(engine.search(.init(text: "npm")).map(\.id) == ["exact", "path", "ai"])
    }

    @Test("中文、大小写和宽字符规范化后可搜索")
    func normalizesText() {
        let engine = ResultSearchEngine(documents: [
            .fixture(id: "one", basename: "Ｃａｃｈｅ", tags: ["开发工具缓存"]),
        ])
        #expect(engine.search(.init(text: "cache")).map(\.id) == ["one"])
        #expect(engine.search(.init(text: "开发 缓存")).map(\.id) == ["one"])
    }

    @Test("无 AI 结果仍可按事实搜索")
    func worksWithoutAssessment() {
        let engine = ResultSearchEngine(documents: [.fixture(id: "one", path: "/tmp/cache", aiText: nil)])
        #expect(engine.search(.init(text: "cache")).count == 1)
    }

    @Test("所有 token 都必须命中")
    func allTokensMustMatch() {
        let engine = ResultSearchEngine(documents: [
            .fixture(id: "both", basename: "npm", tags: ["缓存"]),
            .fixture(id: "partial", basename: "npm"),
        ])
        #expect(engine.search(.init(text: "npm 缓存")).map(\.id) == ["both"])
    }

    @Test("风险、建议、分析状态、模块和最小大小可组合筛选")
    func combinesFilters() {
        let query = ResultSearchQuery(
            text: "",
            modules: [.xcode],
            risks: [.low],
            recommendations: [.delete],
            assessmentStatuses: [.cached, .fresh],
            minimumAllocatedSize: 1_000
        )
        let matching = SearchDocument.fixture(
            id: "matching", module: .xcode, allocatedSize: 2_000,
            risk: .low, recommendation: .delete, assessmentStatus: .cached
        )
        let nonMatching = SearchDocument.fixture(
            id: "nonMatching", module: .xcode, allocatedSize: 50,
            risk: .high, recommendation: .keep, assessmentStatus: .notAnalyzed
        )
        let result = ResultSearchEngine(documents: [matching, nonMatching]).search(query)
        #expect(result.map(\.id) == ["matching"])
    }

    @Test("可操作性排序：delete+low 排在 keep+high 之前")
    func actionabilitySort() {
        let engine = ResultSearchEngine(documents: [
            .fixture(id: "keep-high", risk: .high, recommendation: .keep),
            .fixture(id: "delete-low", risk: .low, recommendation: .delete),
            .fixture(id: "inspect-medium", risk: .medium, recommendation: .inspect),
            .fixture(id: "unknown"),
        ])
        let result = engine.search(.init(text: "", sortMode: .actionability))
        #expect(result.map(\.id) == ["delete-low", "inspect-medium", "keep-high", "unknown"])
    }

    @Test("大小排序按实际占用降序")
    func sizeSort() {
        let engine = ResultSearchEngine(documents: [
            .fixture(id: "small", allocatedSize: 100),
            .fixture(id: "large", allocatedSize: 10_000),
            .fixture(id: "medium", allocatedSize: 1_000),
        ])
        let result = engine.search(.init(text: "", sortMode: .size))
        #expect(result.map(\.id) == ["large", "medium", "small"])
    }

    @Test("重复运行结果顺序一致")
    func stableOrder() {
        let documents = (0..<100).map { index in
            SearchDocument.fixture(
                id: "doc\(index)",
                basename: "cache\(index % 7)",
                allocatedSize: Int64((index * 7919) % 5000)
            )
        }
        let engine = ResultSearchEngine(documents: documents)
        let first = engine.search(.init(text: "cache")).map(\.id)
        let second = engine.search(.init(text: "cache")).map(\.id)
        #expect(first == second)
        #expect(!first.isEmpty)
    }

    @Test("增量索引对所有排序与筛选保持直接 engine parity")
    func incrementalIndexMatchesDirectEngine() async {
        let initial = [
            SearchDocument.fixture(
                id: "a", basename: "npm cache", tags: ["package"], module: .developerCaches,
                allocatedSize: 500, risk: .low, recommendation: .delete,
                confidence: .high, assessmentStatus: .cached
            ),
            SearchDocument.fixture(
                id: "b", basename: "Docker logs", path: "/tmp/npm/docker", tags: ["container"],
                module: .docker, allocatedSize: 4_000, risk: .high,
                recommendation: .inspect, confidence: .medium, assessmentStatus: .fresh
            ),
            SearchDocument.fixture(
                id: "c", basename: "DerivedData", aiText: "npm 构建缓存", module: .xcode,
                allocatedSize: 20_000, risk: .medium, recommendation: .keep,
                confidence: .low, assessmentStatus: .loading
            ),
            SearchDocument.fixture(
                id: "d", basename: "Other", module: .systemLogs,
                allocatedSize: 100, assessmentStatus: .notAnalyzed
            ),
        ]
        let updatedB = SearchDocument.fixture(
            id: "b", basename: "Docker npm logs", tags: ["container", "updated"],
            module: .docker, allocatedSize: 8_000, risk: .low,
            recommendation: .delete, confidence: .high, assessmentStatus: .fresh
        )
        let appended = SearchDocument.fixture(
            id: "e", basename: "npm archive", module: .xcode,
            allocatedSize: 16_000, risk: .critical, recommendation: .inspect,
            confidence: .medium, assessmentStatus: .failed
        )
        let current = [initial[0], updatedB, initial[2], appended]
        let index = ResultSearchIndex()
        await index.replaceAll(initial)
        await index.upsert([updatedB, appended])
        await index.remove(ids: ["d"])
        let direct = ResultSearchEngine(documents: current)
        let queries = [
            ResultSearchQuery(text: "npm", sortMode: .relevance),
            ResultSearchQuery(text: "", sortMode: .actionability),
            ResultSearchQuery(text: "", sortMode: .size),
            ResultSearchQuery(text: "", modules: [.xcode]),
            ResultSearchQuery(text: "", risks: [.low]),
            ResultSearchQuery(text: "", recommendations: [.inspect]),
            ResultSearchQuery(text: "", assessmentStatuses: [.fresh, .failed]),
            ResultSearchQuery(text: "", minimumAllocatedSize: 10_000),
            ResultSearchQuery(
                text: "npm", modules: [.xcode], risks: [.medium, .critical],
                recommendations: [.keep, .inspect],
                assessmentStatuses: [.loading, .failed], minimumAllocatedSize: 10_000,
                sortMode: .actionability
            ),
        ]

        for query in queries {
            let expected = direct.search(query).map(\.id)
            let actual = await index.searchIDs(query)
            #expect(actual == expected)
            #expect(Set(actual).count == actual.count)
        }
    }
}
