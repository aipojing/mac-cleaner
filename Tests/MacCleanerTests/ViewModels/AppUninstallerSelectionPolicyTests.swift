import Foundation
import Testing
@testable import MacCleanerCore

@Suite("App uninstaller selection policy")
struct AppUninstallerSelectionPolicyTests {
    private let identity = FileIdentity(device: 1, inode: 2, kind: .regularFile)

    @Test("批量选择只接受有身份的专属关联")
    func bulkSelectionRequiresExclusiveOwnershipAndIdentity() {
        #expect(item(.exclusive, identity: identity).canBulkSelect)
        #expect(!item(.shared, identity: identity).canBulkSelect)
        #expect(!item(.heuristic, identity: identity).canBulkSelect)
        #expect(!item(.unknown, identity: identity).canBulkSelect)
        #expect(!item(.exclusive, identity: nil).canBulkSelect)
    }

    @Test("逐项选择接受所有归属类型但始终要求身份")
    func individualSelectionOnlyRequiresIdentity() {
        for ownership in [
            ResidualOwnership.exclusive, .shared, .heuristic, .unknown,
        ] {
            #expect(item(ownership, identity: identity).canSelectIndividually)
            #expect(!item(ownership, identity: nil).canSelectIndividually)
        }
    }

    @Test("归属展示文案与证据摘要稳定")
    func ownershipPresentationAndEvidenceSummary() {
        #expect(item(.exclusive, identity: identity).ownershipPresentation.label == "专属关联")
        #expect(item(.shared, identity: identity).ownershipPresentation.label == "多个应用共享")
        #expect(item(.heuristic, identity: identity).ownershipPresentation.label == "名称推测")
        #expect(item(.unknown, identity: identity).ownershipPresentation.label == "归属未知")

        let item = ResidualItem(
            path: "/tmp/demo",
            name: "demo",
            size: 1,
            fileIdentity: identity,
            ownership: .heuristic,
            associatedApplicationKeys: [],
            evidence: [
                ResidualEvidence(code: "name-boundary", detail: "名称边界匹配 Demo"),
                ResidualEvidence(code: "fallback", detail: ""),
            ]
        )
        #expect(item.evidenceSummary == "名称边界匹配 Demo（name-boundary） · fallback")
    }

    private func item(
        _ ownership: ResidualOwnership,
        identity: FileIdentity?
    ) -> ResidualItem {
        ResidualItem(
            path: "/tmp/\(ownership.rawValue)",
            name: ownership.rawValue,
            size: 1,
            fileIdentity: identity,
            ownership: ownership,
            associatedApplicationKeys: [],
            evidence: []
        )
    }
}
