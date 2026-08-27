import Testing
@testable import MacCleanerCore

@Suite("Result search performance contract")
struct ResultSearchPerformanceContractTests {
    @Test("10000 文档生产 actor 生命周期只构建一次并稳定复用查询 snapshot")
    func productionIndexLifecycleHasTruthfulStableMetrics() async {
        let fixtureCount = 10_000
        let updateCount = 1_000
        let documents = makePerformanceDocuments(count: fixtureCount, seed: 42)
        #expect(documents.count == 10_000)
        #expect(performanceQueries.count == 20)

        let index = ResultSearchIndex()
        await index.beginFullBuild(generation: 1)
        let fullBuildAccepted = await index.replaceAll(documents, generation: 1)
        #expect(fullBuildAccepted)

        let updateDocuments = documents.prefix(updateCount).enumerated().map {
            updatedPerformanceDocument($0.element, offset: $0.offset)
        }
        let updateIDs = updateDocuments.map(\.id)
        let tokens = await index.beginIncrementalUpdate(ids: updateIDs)
        let updates = updateDocuments.compactMap { document in
            tokens[document.id].map {
                ResultSearchIndex.IncrementalUpdate(document: document, token: $0)
            }
        }
        let updateResult = await index.upsertIfCurrent(updates)
        #expect(updates.count == 1_000)
        #expect(updateResult.acceptedDocumentCount == 1_000)
        #expect(updateResult.acceptedIDs == Set(updateIDs))

        for _ in 0..<5 {
            for query in performanceQueries {
                _ = await index.searchIDs(.init(text: query))
            }
        }

        let beforeMeasuredQueries = await index.metrics
        let firstRound = await runPerformanceQueryRound(index: index)
        let secondRound = await runPerformanceQueryRound(index: index)
        let afterMeasuredQueries = await index.metrics

        #expect(firstRound == secondRound)
        #expect(firstRound.count == 20)
        #expect(afterMeasuredQueries.fullBuildCount == 1)
        #expect(afterMeasuredQueries.batchUpsertCount == 1)
        #expect(afterMeasuredQueries.documentNormalizationCount == fixtureCount + updateCount)
        #expect(
            afterMeasuredQueries.documentNormalizationCount
                - beforeMeasuredQueries.documentNormalizationCount == 0
        )
        #expect(afterMeasuredQueries.queryCount - beforeMeasuredQueries.queryCount == 40)
    }
}

private let performanceQueries = [
    "npm", "cache", "构建", "缓存", "docker", "photo", "DerivedData",
    "报告", "log", "backup", "图像处理", "system cache", "build 产物",
    "开发 缓存", "Library", "gradle", "临时文件", "node", "raw", "不存在的词xyz",
]

private func runPerformanceQueryRound(index: ResultSearchIndex) async -> [[String]] {
    var results: [[String]] = []
    results.reserveCapacity(performanceQueries.count)
    for query in performanceQueries {
        results.append(await index.searchIDs(.init(text: query)))
    }
    return results
}

private func updatedPerformanceDocument(
    _ document: SearchDocument,
    offset: Int
) -> SearchDocument {
    SearchDocument(
        id: document.id,
        basename: document.basename,
        path: document.path,
        tags: document.tags,
        bundleIdentifier: document.bundleIdentifier,
        aiText: "benchmark-updated-ai-\(offset) 可安全删除的临时文件",
        module: document.module,
        allocatedSize: document.allocatedSize,
        risk: .low,
        recommendation: .delete,
        confidence: .high,
        assessmentStatus: .fresh
    )
}

private func makePerformanceDocuments(count: Int, seed: UInt64) -> [SearchDocument] {
    let basenames = [
        "npm", "Cache", "DerivedData", "gradle", "Docker.raw", "photo",
        "报告", "缓存", "build", "node_modules", "backup", "日志",
    ]
    let directories = ["Caches", "Developer", "Library", "Documents", "tmp", "Downloads", "构建", "应用"]
    let tags = ["cache", "developer-tool", "npm", "large-file", "log", "开发工具缓存", "应用缓存", "docker"]
    let aiTexts: [String?] = ["图像处理服务", "构建产物缓存", "system cache data", "可安全删除的临时文件", nil, nil]
    let risks: [AIRiskLevel?] = [.low, .medium, .high, .unknown, nil, nil]
    let recommendations: [AIRecommendation?] = [.delete, .inspect, .keep, .unknown, nil, nil]
    let confidences: [AIConfidence?] = [.low, .medium, .high, nil]
    let modules: [ModuleIdentifier?] = ModuleIdentifier.allCases.map { $0 } + [nil]
    var random = SearchPerformanceLCG(seed: seed)

    return (0..<count).map { index in
        let basename = random.pick(basenames) + (random.int(4) == 0 ? "\(index)" : "")
        let path = "/\(random.pick(directories))/\(random.pick(directories))/\(basename)"
        let documentTags = (0...random.int(3)).map { _ in random.pick(tags) }
        return SearchDocument(
            id: "doc-\(index)",
            basename: basename,
            path: path,
            tags: documentTags,
            bundleIdentifier: random.int(5) == 0 ? "com.example.\(random.int(1_000))" : nil,
            aiText: random.pick(aiTexts),
            module: random.pick(modules),
            allocatedSize: Int64(random.next() % 10_000_000_000),
            risk: random.pick(risks),
            recommendation: random.pick(recommendations),
            confidence: random.pick(confidences),
            assessmentStatus: random.pick(AssessmentStatus.allCases)
        )
    }
}

private struct SearchPerformanceLCG {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state >> 11
    }

    mutating func pick<T>(_ values: [T]) -> T {
        values[Int(next() % UInt64(values.count))]
    }

    mutating func int(_ upperBound: Int) -> Int {
        Int(next() % UInt64(upperBound))
    }
}
