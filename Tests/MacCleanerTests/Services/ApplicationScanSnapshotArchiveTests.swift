import Foundation
import Testing
@testable import MacCleanerCore

@Suite("Application scan snapshot archive")
struct ApplicationScanSnapshotArchiveTests {
    private func makeSnapshot() -> (ApplicationScanSnapshot, InstalledApp) {
        let key = ApplicationCatalogKey(bundleIdentifier: "com.acme.widget", canonicalPath: "/Applications/Widget.app")
        let identity = FileIdentity(device: 1, inode: 42, kind: .directory)
        let app = InstalledApp(
            catalogKey: key, name: "Widget", executableName: "widget", bundleID: "com.acme.widget",
            version: "2.0", path: "/Applications/Widget.app", bundleSize: 1_000, iconPath: "icon.icns",
            vendorToken: "acme", productToken: "widget", fileIdentity: identity
        )
        let item = ResidualItem(
            path: "/Users/u/Library/Caches/com.acme.widget", name: "com.acme.widget", size: 300,
            fileIdentity: identity, ownership: .exclusive, associatedApplicationKeys: [key],
            evidence: [ResidualEvidence(code: "bundle.exact", detail: "caches:com.acme.widget")]
        )
        let residuals = AppResidualFiles(groups: [ResidualGroup(id: "caches", label: "Caches", items: [item])])
        let catalog = InstalledApplicationCatalog(applications: [app])
        let snapshot = ApplicationScanSnapshot(
            catalog: catalog,
            residuals: ResidualDiscoverySnapshot(
                residualsByApplicationKey: [key: residuals],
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
        return (snapshot, app)
    }

    private func temporaryFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("scan-cache-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("cache.json")
    }

    @Test func storeRoundTripsAppsAndResiduals() throws {
        let (snapshot, app) = makeSnapshot()
        let url = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = ApplicationScanSnapshotCacheStore(fileURL: url)

        store.save(snapshot)
        let restored = try #require(store.load())

        let restoredApp = try #require(restored.catalog.byKey[app.catalogKey])
        #expect(restoredApp.name == "Widget")
        #expect(restoredApp.bundleSize == 1_000)
        #expect(restoredApp.fileIdentity == app.fileIdentity)
        let residuals = restored.residuals.residuals(for: app.catalogKey)
        #expect(residuals.totalSize == snapshot.residuals.residuals(for: app.catalogKey).totalSize)
        #expect(residuals.totalItemCount == 1)
        let item = try #require(residuals.groups.first?.items.first)
        #expect(item.path == "/Users/u/Library/Caches/com.acme.widget")
        #expect(item.ownership == .exclusive)
        #expect(item.evidence.first?.code == "bundle.exact")
        #expect(restored.completedAt == Date(timeIntervalSince1970: 100))
    }

    @Test func missingCorruptOrClearedCacheLoadsNothing() throws {
        let (snapshot, _) = makeSnapshot()
        let url = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = ApplicationScanSnapshotCacheStore(fileURL: url)
        #expect(store.load() == nil)

        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        #expect(store.load() == nil)

        store.save(snapshot)
        #expect(store.load() != nil)
        store.clear()
        #expect(store.load() == nil)
    }

    @Test func otherArchiveVersionsAreIgnored() throws {
        let (snapshot, _) = makeSnapshot()
        let data = try JSONEncoder().encode(ApplicationScanSnapshotArchive(snapshot: snapshot))
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["version"] = 999
        let altered = try JSONSerialization.data(withJSONObject: object)
        let archive = try JSONDecoder().decode(ApplicationScanSnapshotArchive.self, from: altered)
        #expect(archive.snapshot() == nil)
    }
}
