import Foundation
import Testing
@testable import MacCleanerCore

@Suite("Result search index")
struct ResultSearchIndexTests {
    @Test("replaceAll 首次 ID 定位、末次文档生效且只计一次 full build")
    func replaceAllDeduplicatesWithStablePositionAndLastContent() async {
        let index = ResultSearchIndex()

        await index.replaceAll([
            .fixture(id: "a", basename: "first-a"),
            .fixture(id: "b", basename: "only-b"),
            .fixture(id: "a", basename: "last-a"),
        ])

        let allIDs = await index.allIDs
        let lastMatches = await index.searchIDs(.init(text: "last-a"))
        let firstMatches = await index.searchIDs(.init(text: "first-a"))
        let metrics = await index.metrics
        #expect(allIDs == ["a", "b"])
        #expect(lastMatches == ["a"])
        #expect(firstMatches.isEmpty)
        #expect(metrics.fullBuildCount == 1)
        #expect(metrics.batchUpsertCount == 0)
        #expect(metrics.documentNormalizationCount == 3)
        #expect(metrics.queryCount == 2)
    }

    @Test("versioned full build 在 actor 内只接受最新 generation")
    func versionedReplaceIsAtomicallyLatestWins() async {
        let index = ResultSearchIndex()
        await index.beginFullBuild(generation: 1)
        await index.beginFullBuild(generation: 2)

        let acceptedNew = await index.replaceAll(
            [.fixture(id: "new", basename: "new-snapshot")],
            generation: 2
        )
        let rejectedOld = await index.replaceAll(
            [.fixture(id: "old", basename: "old-snapshot")],
            generation: 1
        )
        await index.beginFullBuild(generation: 3)
        let rejectedAfterFailedNewerBuild = await index.replaceAll(
            [.fixture(id: "new", basename: "generation-two-retry")],
            generation: 2
        )

        let ids = await index.allIDs
        let currentMatches = await index.searchIDs(.init(text: "new-snapshot"))
        let staleMatches = await index.searchIDs(.init(text: "old-snapshot"))
        let metrics = await index.metrics
        #expect(acceptedNew)
        #expect(!rejectedOld)
        #expect(!rejectedAfterFailedNewerBuild)
        #expect(ids == ["new"])
        #expect(currentMatches == ["new"])
        #expect(staleMatches.isEmpty)
        #expect(metrics.fullBuildCount == 1)
        #expect(metrics.documentNormalizationCount == 1)
    }

    @Test("已取消 build 即使 generation 尚为 latest 也不能提交")
    func cancelledVersionedReplaceIsRejected() async {
        let index = ResultSearchIndex()
        await index.beginFullBuild(generation: 1)

        let publish = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await index.replaceAll(
                [.fixture(id: "cancelled", basename: "cancelled-snapshot")],
                generation: 1
            )
        }
        let accepted = await publish.value

        let ids = await index.allIDs
        let metrics = await index.metrics
        #expect(!accepted)
        #expect(ids.isEmpty)
        #expect(metrics.fullBuildCount == 0)
        #expect(metrics.documentNormalizationCount == 0)
    }

    @Test("batch upsert 原位更新、首见顺序追加且末次内容生效")
    func batchUpsertPreservesStableOrder() async {
        let index = ResultSearchIndex()
        await index.replaceAll([
            .fixture(id: "a"),
            .fixture(id: "b", basename: "old-b"),
            .fixture(id: "c"),
        ])

        await index.upsert([
            .fixture(id: "b", basename: "intermediate-b"),
            .fixture(id: "d", basename: "first-d"),
            .fixture(id: "e"),
            .fixture(id: "d", basename: "last-d"),
            .fixture(id: "b", basename: "last-b"),
        ])

        let allIDs = await index.allIDs
        let bMatches = await index.searchIDs(.init(text: "last-b"))
        let dMatches = await index.searchIDs(.init(text: "last-d"))
        let staleMatches = await index.searchIDs(.init(text: "intermediate-b"))
        let metrics = await index.metrics
        #expect(allIDs == ["a", "b", "c", "d", "e"])
        #expect(bMatches == ["b"])
        #expect(dMatches == ["d"])
        #expect(staleMatches.isEmpty)
        #expect(metrics.fullBuildCount == 1)
        #expect(metrics.batchUpsertCount == 1)
        #expect(metrics.documentNormalizationCount == 8)
    }

    @Test("空 upsert 是不重建、不计 batch、也不计文档的 no-op")
    func emptyUpsertIsNoOp() async {
        let index = ResultSearchIndex()
        await index.replaceAll([.fixture(id: "a")])
        let before = await index.metrics

        await index.upsert([])

        let after = await index.metrics
        let allIDs = await index.allIDs
        #expect(after == before)
        #expect(allIDs == ["a"])
    }

    @Test("同 ID 只接受最新登记的 incremental revision，旧提交严格 no-op")
    func conditionalUpsertRejectsOlderRevisionForSameID() async {
        let index = ResultSearchIndex()
        await index.replaceAll([.fixture(id: "a", aiText: "initial-token")])
        let older = await index.beginIncrementalUpdate(ids: ["a"])["a"]!
        let latest = await index.beginIncrementalUpdate(ids: ["a"])["a"]!

        let accepted = await index.upsertIfCurrent([
            .init(
                document: .fixture(
                    id: "a",
                    aiText: "cached-latest-token",
                    assessmentStatus: .cached
                ),
                token: latest
            ),
        ])
        let metricsAfterLatest = await index.metrics
        let rejected = await index.upsertIfCurrent([
            .init(
                document: .fixture(
                    id: "a",
                    aiText: "loading-stale-token",
                    assessmentStatus: .loading
                ),
                token: older
            ),
        ])
        let metricsAfterRejected = await index.metrics

        #expect(accepted.acceptedIDs == ["a"])
        #expect(accepted.acceptedDocumentCount == 1)
        #expect(rejected.acceptedIDs.isEmpty)
        #expect(rejected.acceptedDocumentCount == 0)
        #expect(metricsAfterRejected == metricsAfterLatest)
        #expect(await index.searchIDs(.init(text: "cached-latest-token")) == ["a"])
        #expect(await index.searchIDs(.init(text: "loading-stale-token")).isEmpty)
    }

    @Test("不同 ID 的 incremental revision 相互独立")
    func conditionalUpsertRevisionsAreIndependentPerID() async {
        let index = ResultSearchIndex()
        await index.replaceAll([
            .fixture(id: "a", aiText: "initial-a"),
            .fixture(id: "b", aiText: "initial-b"),
        ])
        let first = await index.beginIncrementalUpdate(ids: ["a", "b"])
        let latestA = await index.beginIncrementalUpdate(ids: ["a"])["a"]!

        async let acceptedA = index.upsertIfCurrent([
            .init(
                document: .fixture(id: "a", aiText: "latest-a-token"),
                token: latestA
            ),
        ])
        async let acceptedB = index.upsertIfCurrent([
            .init(
                document: .fixture(id: "b", aiText: "still-current-b-token"),
                token: first["b"]!
            ),
        ])
        let concurrentResults = await [acceptedA, acceptedB]
        let rejectedOldA = await index.upsertIfCurrent([
            .init(
                document: .fixture(id: "a", aiText: "stale-a-token"),
                token: first["a"]!
            ),
        ])

        #expect(Set(concurrentResults.flatMap(\.acceptedIDs)) == ["a", "b"])
        #expect(concurrentResults.reduce(0) { $0 + $1.acceptedDocumentCount } == 2)
        #expect(rejectedOldA.acceptedDocumentCount == 0)
        #expect(await index.searchIDs(.init(text: "latest-a-token")) == ["a"])
        #expect(await index.searchIDs(.init(text: "still-current-b-token")) == ["b"])
        #expect(await index.searchIDs(.init(text: "stale-a-token")).isEmpty)
    }

    @Test("新 full build 开始即使尚未发布也会作废旧 incremental token")
    func fullBuildStartInvalidatesOlderIncrementalToken() async {
        let index = ResultSearchIndex()
        await index.replaceAll([.fixture(id: "a", aiText: "original-token")])
        let token = await index.beginIncrementalUpdate(ids: ["a"])["a"]!

        await index.beginFullBuild(generation: 1)
        let beforeRejectedUpsert = await index.metrics
        let rejected = await index.upsertIfCurrent([
            .init(
                document: .fixture(id: "a", aiText: "stale-after-build-token"),
                token: token
            ),
        ])
        let afterRejectedUpsert = await index.metrics

        #expect(rejected.acceptedDocumentCount == 0)
        #expect(afterRejectedUpsert == beforeRejectedUpsert)
        #expect(await index.searchIDs(.init(text: "original-token")) == ["a"])
        #expect(await index.searchIDs(.init(text: "stale-after-build-token")).isEmpty)
    }

    @Test("conditional batch 只统计实际接受文档并仅作一次原子 batch")
    func conditionalBatchMetricsCountOnlyAcceptedDocuments() async {
        let index = ResultSearchIndex()
        await index.replaceAll([
            .fixture(id: "a", aiText: "initial-a"),
            .fixture(id: "b", aiText: "initial-b"),
        ])
        let first = await index.beginIncrementalUpdate(ids: ["a", "b"])
        _ = await index.beginIncrementalUpdate(ids: ["a"])
        let before = await index.metrics

        let partiallyAccepted = await index.upsertIfCurrent([
            .init(
                document: .fixture(id: "a", aiText: "rejected-a-token"),
                token: first["a"]!
            ),
            .init(
                document: .fixture(id: "b", aiText: "accepted-b-token"),
                token: first["b"]!
            ),
        ])
        let afterPartial = await index.metrics
        let whollyRejected = await index.upsertIfCurrent([
            .init(
                document: .fixture(id: "a", aiText: "still-rejected-a-token"),
                token: first["a"]!
            ),
        ])
        let afterRejected = await index.metrics

        #expect(partiallyAccepted.acceptedIDs == ["b"])
        #expect(partiallyAccepted.acceptedDocumentCount == 1)
        #expect(afterPartial.batchUpsertCount == before.batchUpsertCount + 1)
        #expect(afterPartial.documentNormalizationCount == before.documentNormalizationCount + 1)
        #expect(whollyRejected.acceptedDocumentCount == 0)
        #expect(afterRejected == afterPartial)
        #expect(await index.searchIDs(.init(text: "accepted-b-token")) == ["b"])
        #expect(await index.searchIDs(.init(text: "rejected-a-token")).isEmpty)
    }

    @Test("remove 不重排 survivor，未知或空 ID 是 no-op")
    func removePreservesSurvivorOrderAndNoOpSemantics() async {
        let index = ResultSearchIndex()
        await index.replaceAll((0..<5).map { .fixture(id: "doc\($0)") })

        await index.remove(ids: ["doc1", "missing", "doc3"])
        let survivors = await index.allIDs
        let afterChange = await index.metrics
        await index.remove(ids: ["missing"])
        await index.remove(ids: [])
        let afterNoOps = await index.metrics

        #expect(survivors == ["doc0", "doc2", "doc4"])
        #expect(afterNoOps == afterChange)
    }

    @Test("查询只复用 engine snapshot 并如实累计 query count")
    func queriesDoNotRebuildDocuments() async {
        let index = ResultSearchIndex()
        await index.replaceAll((0..<1_000).map {
            .fixture(id: "doc\($0)", basename: "cache-\($0)", tags: ["构建", "npm", "docker"])
        })
        let before = await index.metrics

        for query in ["cache", "npm", "构建", "docker"] {
            _ = await index.searchIDs(.init(text: query))
        }

        let after = await index.metrics
        #expect(after.fullBuildCount == before.fullBuildCount)
        #expect(after.batchUpsertCount == before.batchUpsertCount)
        #expect(after.documentNormalizationCount == before.documentNormalizationCount)
        #expect(after.queryCount == before.queryCount + 4)
    }

    @Test("并发 query、upsert、remove 返回 actor 隔离的无重复 snapshot")
    func concurrentOperationsReturnDuplicateFreeSnapshots() async {
        let index = ResultSearchIndex()
        await index.replaceAll((0..<100).map {
            .fixture(id: "base-\($0)", basename: "cache-\($0)")
        })

        let querySnapshots = await withTaskGroup(of: [String]?.self, returning: [[String]].self) { group in
            for operation in 0..<180 {
                group.addTask {
                    switch operation % 3 {
                    case 0:
                        return await index.searchIDs(.init(text: "cache"))
                    case 1:
                        let id = "new-\(operation % 17)"
                        await index.upsert([
                            .fixture(id: id, basename: "cache-first-\(operation)"),
                            .fixture(id: id, basename: "cache-last-\(operation)"),
                        ])
                        return nil
                    default:
                        await index.remove(ids: ["base-\(operation % 100)", "absent-\(operation)"])
                        return nil
                    }
                }
            }

            var snapshots: [[String]] = []
            for await snapshot in group {
                if let snapshot { snapshots.append(snapshot) }
            }
            return snapshots
        }

        #expect(querySnapshots.count == 60)
        for snapshot in querySnapshots {
            #expect(Set(snapshot).count == snapshot.count)
        }
        let finalIDs = await index.allIDs
        #expect(Set(finalIDs).count == finalIDs.count)
    }

    @Test("replacingAssessment 只替换 assessment 派生事实并保留 previous")
    func replacingAssessmentPreservesNonAssessmentFactsAndPrevious() async throws {
        let original = SearchDocument.fixture(
            id: "stable-id",
            basename: "Stable Cache",
            path: "/tmp/Stable Cache",
            tags: ["cache", "stable"],
            bundleIdentifier: "com.example.stable",
            aiText: "stale ai text",
            module: .developerCaches,
            allocatedSize: 4_096,
            risk: .critical,
            recommendation: .keep,
            confidence: .low,
            assessmentStatus: .fresh
        )
        let previous = try AIAssessment.fixture(
            summary: "旧结论",
            explanation: "旧结论说明",
            risk: .low,
            recommendation: .delete,
            confidence: .high,
            evidence: ["旧证据一", "旧证据二"]
        )

        let loading = original.replacingAssessment(state: .loading(previous: previous))
        let failed = original.replacingAssessment(
            state: .failed(message: "network", previous: previous)
        )
        let noAssessment = original.replacingAssessment(state: .notConfigured)

        for replacement in [loading, failed, noAssessment] {
            #expect(replacement.id == original.id)
            #expect(replacement.basename == original.basename)
            #expect(replacement.path == original.path)
            #expect(replacement.tags == original.tags)
            #expect(replacement.bundleIdentifier == original.bundleIdentifier)
            #expect(replacement.module == original.module)
            #expect(replacement.allocatedSize == original.allocatedSize)
        }
        let expectedText = ([previous.summary, previous.explanation] + previous.evidence)
            .joined(separator: " ")
        #expect(loading.aiText == expectedText)
        #expect(loading.risk == previous.risk)
        #expect(loading.recommendation == previous.recommendation)
        #expect(loading.confidence == previous.confidence)
        #expect(loading.assessmentStatus == .loading)
        #expect(loading.normalizedBasename == original.normalizedBasename)
        #expect(loading.normalizedPathComponents == original.normalizedPathComponents)
        #expect(loading.normalizedTags == original.normalizedTags)
        #expect(loading.normalizedBundleIdentifier == original.normalizedBundleIdentifier)
        #expect(loading.normalizedAIText == SearchTextNormalizer.normalize(expectedText))
        #expect(failed.aiText == expectedText)
        #expect(failed.risk == previous.risk)
        #expect(failed.recommendation == previous.recommendation)
        #expect(failed.confidence == previous.confidence)
        #expect(failed.assessmentStatus == .failed)
        #expect(noAssessment.aiText == nil)
        #expect(noAssessment.risk == nil)
        #expect(noAssessment.recommendation == nil)
        #expect(noAssessment.confidence == nil)
        #expect(noAssessment.assessmentStatus == .notConfigured)
    }
}
