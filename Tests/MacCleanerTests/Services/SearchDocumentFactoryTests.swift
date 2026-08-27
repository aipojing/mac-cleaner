import Foundation
import Testing
@testable import MacCleanerCore

@Suite("Search document factory")
struct SearchDocumentFactoryTests {
    @Test("nil assessment 保持当前事实映射")
    func mapsFactsWithoutAssessment() {
        let item = CleanableItem(
            path: "/tmp/Example Cache",
            displayName: "示例缓存",
            size: 1_000,
            category: .developerCaches,
            evidenceTags: ["npm", "cache"],
            allocatedSize: 4_096
        )

        let document = SearchDocumentFactory().makeDocument(
            item: item,
            assessmentState: nil
        )

        #expect(document.id == item.id.uuidString)
        #expect(document.basename == "Example Cache")
        #expect(document.path == item.path)
        #expect(document.tags == item.evidenceTags + [item.displayName])
        #expect(document.bundleIdentifier == nil)
        #expect(document.aiText == nil)
        #expect(document.module == item.category)
        #expect(document.allocatedSize == item.allocatedSize)
        #expect(document.risk == nil)
        #expect(document.recommendation == nil)
        #expect(document.confidence == nil)
        #expect(document.assessmentStatus == .notAnalyzed)
    }

    @Test("loading 和 failed 精确保留 previous assessment 文本与判断")
    func mapsLoadingAndFailedPreviousAssessment() throws {
        let item = CleanableItem(
            path: "/tmp/cache",
            displayName: "缓存",
            size: 100,
            category: .xcode,
            evidenceTags: ["build"]
        )
        let assessment = try AIAssessment.fixture(
            summary: "旧摘要",
            explanation: "旧解释",
            risk: .high,
            recommendation: .inspect,
            confidence: .high,
            evidence: ["证据一", "证据二"]
        )
        let expectedText = ([assessment.summary, assessment.explanation] + assessment.evidence)
            .joined(separator: " ")
        let factory = SearchDocumentFactory()

        let loading = factory.makeDocument(
            item: item,
            assessmentState: .loading(previous: assessment)
        )
        let failed = factory.makeDocument(
            item: item,
            assessmentState: .failed(message: "offline", previous: assessment)
        )

        for document in [loading, failed] {
            #expect(document.aiText == expectedText)
            #expect(document.risk == assessment.risk)
            #expect(document.recommendation == assessment.recommendation)
            #expect(document.confidence == assessment.confidence)
        }
        #expect(loading.assessmentStatus == .loading)
        #expect(failed.assessmentStatus == .failed)
    }

    @Test("无 previous 的状态不产生 AI 事实且状态保持精确")
    func mapsAssessmentStatesWithoutInventingFacts() {
        let item = CleanableItem(
            path: "/tmp/cache",
            displayName: "缓存",
            size: 100,
            category: .developerCaches
        )
        let factory = SearchDocumentFactory()
        let states: [(AIAssessmentState, AssessmentStatus)] = [
            (.notConfigured, .notConfigured),
            (.notAnalyzed, .notAnalyzed),
            (.loading(previous: nil), .loading),
            (.failed(message: "offline", previous: nil), .failed),
        ]

        for (state, expectedStatus) in states {
            let document = factory.makeDocument(item: item, assessmentState: state)
            #expect(document.aiText == nil)
            #expect(document.risk == nil)
            #expect(document.recommendation == nil)
            #expect(document.confidence == nil)
            #expect(document.assessmentStatus == expectedStatus)
        }
    }
}
