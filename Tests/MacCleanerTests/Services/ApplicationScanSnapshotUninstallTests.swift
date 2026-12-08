import Foundation
import Testing
@testable import MacCleanerCore

@Suite("Application scan snapshot after uninstall")
struct ApplicationScanSnapshotUninstallTests {
    private func app(_ name: String) -> InstalledApp {
        let path = "/Applications/\(name).app"
        return InstalledApp(
            catalogKey: ApplicationCatalogKey(bundleIdentifier: "com.example.\(name)", canonicalPath: path),
            name: name, executableName: name, bundleID: "com.example.\(name)", version: "1.0",
            path: path, bundleSize: 1_000, iconPath: nil, vendorToken: "example", productToken: name,
            fileIdentity: nil
        )
    }

    private func item(_ path: String, size: Int64, inode: UInt64) -> ResidualItem {
        ResidualItem(
            path: path, name: (path as NSString).lastPathComponent, size: size,
            fileIdentity: FileIdentity(device: 1, inode: inode, kind: .regularFile),
            ownership: .exclusive, associatedApplicationKeys: [], evidence: []
        )
    }

    private func snapshot(
        _ entries: [(InstalledApp, AppResidualFiles)]
    ) -> ApplicationScanSnapshot {
        let catalog = InstalledApplicationCatalog(applications: entries.map(\.0))
        return ApplicationScanSnapshot(
            catalog: catalog,
            residuals: ResidualDiscoverySnapshot(
                residualsByApplicationKey: Dictionary(
                    uniqueKeysWithValues: entries.map { ($0.0.catalogKey, $0.1) }
                ),
                rootSignatures: [:],
                catalogGeneration: catalog.generation,
                scannedAt: Date(timeIntervalSince1970: 100),
                enumerationMetrics: ResidualDiscoveryEnumerationMetrics(
                    rootEnumerationCounts: [:], vendorEnumerationCounts: [:], launchPlistParseCount: 0,
                    candidateAssociationCount: 0, plannedTraversalRootCount: 0
                ),
                candidateFacts: [],
                diagnostics: []
            ),
            startedAt: Date(timeIntervalSince1970: 90),
            completedAt: Date(timeIntervalSince1970: 100)
        )
    }

    private func report(appRemoved: Bool, residualsRemoved: Int, failedPaths: [String] = []) -> UninstallReport {
        UninstallReport(
            appName: "Target",
            appRemoved: appRemoved,
            residualsRemoved: residualsRemoved,
            appFailure: nil,
            residualFailures: failedPaths.map { FailedItem(path: $0, error: "失败") },
            bytesMovedToTrash: 0
        )
    }

    private struct Fixture {
        let target: InstalledApp
        let other: InstalledApp
        let keep: ResidualItem
        let drop: ResidualItem
        let snapshot: ApplicationScanSnapshot
    }

    private func fixture() -> Fixture {
        let target = app("Target")
        let other = app("Other")
        let keep = item("/tmp/target/keep", size: 100, inode: 1)
        let drop = item("/tmp/target/drop", size: 40, inode: 2)
        let otherItem = item("/tmp/other/data", size: 70, inode: 3)
        let snapshot = snapshot([
            (target, AppResidualFiles(groups: [
                ResidualGroup(id: "caches", label: "Caches", items: [keep, drop]),
            ])),
            (other, AppResidualFiles(groups: [
                ResidualGroup(id: "support", label: "Support", items: [otherItem]),
            ])),
        ])
        return Fixture(target: target, other: other, keep: keep, drop: drop, snapshot: snapshot)
    }

    @Test("移除应用后其余应用及其残留合计不变")
    func appRemovalDropsOnlyTargetApp() {
        let fixture = fixture()
        let before = fixture.snapshot.residuals.residuals(for: fixture.other.catalogKey)

        let derived = fixture.snapshot.applyingUninstall(
            of: fixture.target.catalogKey,
            report: report(appRemoved: true, residualsRemoved: 1),
            submittedResidualPaths: [fixture.drop.path]
        )

        #expect(derived.catalog.applications.map(\.catalogKey) == [fixture.other.catalogKey])
        #expect(derived.catalog.byKey[fixture.target.catalogKey] == nil)
        #expect(derived.residuals.residualsByApplicationKey[fixture.target.catalogKey] == nil)
        #expect(derived.residuals.catalogGeneration == derived.catalog.generation)
        let after = derived.residuals.residuals(for: fixture.other.catalogKey)
        #expect(after.totalSize == before.totalSize)
        #expect(after.totalItemCount == before.totalItemCount)
        #expect(after.groups.flatMap(\.items).map(\.path) == ["/tmp/other/data"])
        #expect(derived.completedAt == fixture.snapshot.completedAt)
        #expect(fixture.snapshot.catalog.applications.count == 2)
    }

    @Test("只删残留时保留应用，去掉已删条目并相应减少合计")
    func residualOnlyRemovalDropsSubmittedItems() {
        let fixture = fixture()
        let before = fixture.snapshot.residuals.residuals(for: fixture.target.catalogKey)

        let derived = fixture.snapshot.applyingUninstall(
            of: fixture.target.catalogKey,
            report: report(appRemoved: false, residualsRemoved: 1),
            submittedResidualPaths: [fixture.drop.path]
        )

        #expect(derived.catalog.applications.map(\.catalogKey)
            == [fixture.target.catalogKey, fixture.other.catalogKey])
        let after = derived.residuals.residuals(for: fixture.target.catalogKey)
        #expect(after.groups.flatMap(\.items).map(\.path) == [fixture.keep.path])
        #expect(after.totalItemCount == before.totalItemCount - 1)
        #expect(after.totalSize == before.totalSize - fixture.drop.size)
        #expect(derived.residuals.residuals(for: fixture.other.catalogKey).totalSize == 70)
        #expect(fixture.snapshot.residuals.residuals(for: fixture.target.catalogKey).totalItemCount == 2)
    }

    @Test("删除失败的条目保留在派生结果中")
    func failedResidualsStay() {
        let fixture = fixture()

        let derived = fixture.snapshot.applyingUninstall(
            of: fixture.target.catalogKey,
            report: report(appRemoved: false, residualsRemoved: 1, failedPaths: [fixture.keep.path]),
            submittedResidualPaths: [fixture.drop.path, fixture.keep.path]
        )

        let paths = derived.residuals.residuals(for: fixture.target.catalogKey)
            .groups.flatMap(\.items).map(\.path)
        #expect(paths == [fixture.keep.path])
    }

    @Test("组内条目全部删除后该组消失")
    func emptiedGroupIsDropped() {
        let fixture = fixture()

        let derived = fixture.snapshot.applyingUninstall(
            of: fixture.target.catalogKey,
            report: report(appRemoved: false, residualsRemoved: 2),
            submittedResidualPaths: [fixture.drop.path, fixture.keep.path]
        )

        #expect(derived.catalog.byKey[fixture.target.catalogKey] != nil)
        #expect(derived.residuals.residuals(for: fixture.target.catalogKey).isEmpty)
    }

    @Test("没有任何删除时原样返回内容")
    func noMutationKeepsContent() {
        let fixture = fixture()

        let derived = fixture.snapshot.applyingUninstall(
            of: fixture.target.catalogKey,
            report: report(appRemoved: false, residualsRemoved: 0, failedPaths: [fixture.drop.path]),
            submittedResidualPaths: [fixture.drop.path]
        )

        #expect(derived.catalog.applications.count == 2)
        #expect(derived.residuals.residuals(for: fixture.target.catalogKey).totalItemCount == 2)
    }
}
