import Foundation

/// Pure value mapping from scan and assessment facts to a normalized search document.
/// This factory performs no filesystem, shell, network, or AI-service access.
public struct SearchDocumentFactory: Sendable {
    public init() {}

    public func makeDocument(
        item: CleanableItem,
        assessmentState: AIAssessmentState?
    ) -> SearchDocument {
        let assessment = assessmentState?.assessment
        return SearchDocument(
            id: item.id.uuidString,
            basename: (item.path as NSString).lastPathComponent,
            path: item.path,
            tags: item.evidenceTags + [item.displayName],
            bundleIdentifier: nil,
            aiText: assessment.map {
                ([$0.summary, $0.explanation] + $0.evidence).joined(separator: " ")
            },
            module: item.category,
            allocatedSize: item.allocatedSize,
            risk: assessment?.risk,
            recommendation: assessment?.recommendation,
            confidence: assessment?.confidence,
            assessmentStatus: AssessmentStatus(assessmentState)
        )
    }
}
