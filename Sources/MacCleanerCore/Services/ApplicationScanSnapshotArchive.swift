import Foundation

/// 应用卸载器扫描结果的可落盘形式。只用于下次打开时先行展示；
/// 卸载始终以新的扫描结果为准。
public struct ApplicationScanSnapshotArchive: Codable, Sendable {
    static let currentVersion = 1

    struct App: Codable, Sendable {
        let key: ApplicationCatalogKey
        let name: String
        let executableName: String?
        let bundleID: String
        let version: String
        let path: String
        let bundleSize: Int64
        let iconPath: String?
        let vendorToken: String?
        let productToken: String?
        let fileIdentity: FileIdentity?
        let residuals: Residuals
    }

    struct Residuals: Codable, Sendable {
        let groups: [Group]
        let totalSize: Int64
        let reclaimableSize: Int64
        let totalItemCount: Int
    }

    struct Group: Codable, Sendable {
        let id: String
        let label: String
        let items: [Item]
        let totalSize: Int64
        let reclaimableSize: Int64
    }

    struct Item: Codable, Sendable {
        let path: String
        let name: String
        let size: Int64
        let fileIdentity: FileIdentity?
        let ownership: ResidualOwnership
        let associatedApplicationKeys: [ApplicationCatalogKey]
        let evidence: [ResidualEvidence]
    }

    let version: Int
    public let completedAt: Date
    let apps: [App]

    public init(snapshot: ApplicationScanSnapshot) {
        version = Self.currentVersion
        completedAt = snapshot.completedAt
        apps = snapshot.catalog.applications.map { app in
            App(
                key: app.catalogKey,
                name: app.name,
                executableName: app.executableName,
                bundleID: app.bundleID,
                version: app.version,
                path: app.path,
                bundleSize: app.bundleSize,
                iconPath: app.iconPath,
                vendorToken: app.vendorToken,
                productToken: app.productToken,
                fileIdentity: app.fileIdentity,
                residuals: Self.archived(snapshot.residuals.residuals(for: app.catalogKey))
            )
        }
    }

    /// 还原为可展示的快照；版本不符时返回 nil。
    public func snapshot() -> ApplicationScanSnapshot? {
        guard version == Self.currentVersion else { return nil }
        let applications = apps.map { app in
            InstalledApp(
                catalogKey: app.key,
                name: app.name,
                executableName: app.executableName,
                bundleID: app.bundleID,
                version: app.version,
                path: app.path,
                bundleSize: app.bundleSize,
                iconPath: app.iconPath,
                vendorToken: app.vendorToken,
                productToken: app.productToken,
                fileIdentity: app.fileIdentity
            )
        }
        let catalog = InstalledApplicationCatalog(applications: applications)
        let residualsByKey = Dictionary(
            apps.map { ($0.key, Self.restored($0.residuals)) },
            uniquingKeysWith: { first, _ in first }
        )
        let residuals = ResidualDiscoverySnapshot(
            residualsByApplicationKey: residualsByKey,
            rootSignatures: [:],
            catalogGeneration: catalog.generation,
            scannedAt: completedAt,
            enumerationMetrics: ResidualDiscoveryEnumerationMetrics(
                rootEnumerationCounts: [:],
                vendorEnumerationCounts: [:],
                launchPlistParseCount: 0,
                candidateAssociationCount: 0,
                plannedTraversalRootCount: 0
            ),
            candidateFacts: [],
            diagnostics: []
        )
        return ApplicationScanSnapshot(
            catalog: catalog,
            residuals: residuals,
            startedAt: completedAt,
            completedAt: completedAt
        )
    }

    private static func archived(_ residuals: AppResidualFiles) -> Residuals {
        Residuals(
            groups: residuals.groups.map { group in
                Group(
                    id: group.id,
                    label: group.label,
                    items: group.items.map { item in
                        Item(
                            path: item.path,
                            name: item.name,
                            size: item.size,
                            fileIdentity: item.fileIdentity,
                            ownership: item.ownership,
                            associatedApplicationKeys: Array(item.associatedApplicationKeys),
                            evidence: item.evidence
                        )
                    },
                    totalSize: group.totalSize,
                    reclaimableSize: group.reclaimableSize
                )
            },
            totalSize: residuals.totalSize,
            reclaimableSize: residuals.reclaimableSize,
            totalItemCount: residuals.totalItemCount
        )
    }

    private static func restored(_ residuals: Residuals) -> AppResidualFiles {
        AppResidualFiles(
            groups: residuals.groups.map { group in
                ResidualGroup(
                    id: group.id,
                    label: group.label,
                    items: group.items.map { item in
                        ResidualItem(
                            path: item.path,
                            name: item.name,
                            size: item.size,
                            fileIdentity: item.fileIdentity,
                            ownership: item.ownership,
                            associatedApplicationKeys: Set(item.associatedApplicationKeys),
                            evidence: item.evidence
                        )
                    },
                    totalSize: group.totalSize,
                    reclaimableSize: group.reclaimableSize
                )
            },
            totalSize: residuals.totalSize,
            reclaimableSize: residuals.reclaimableSize,
            totalItemCount: residuals.totalItemCount
        )
    }
}

/// 上一次卸载器扫描结果的磁盘缓存。
public protocol ApplicationScanSnapshotCaching: Sendable {
    func load() -> ApplicationScanSnapshot?
    func save(_ snapshot: ApplicationScanSnapshot)
    func clear()
}

public struct ApplicationScanSnapshotCacheStore: ApplicationScanSnapshotCaching {
    private let fileURL: URL

    public init(fileURL: URL = Self.defaultFileURL()) {
        self.fileURL = fileURL
    }

    public static func defaultFileURL(home: String = NSHomeDirectory()) -> URL {
        URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent("Library/Application Support/MacCleaner/uninstaller-scan-cache.json")
    }

    /// 文件不存在、损坏或版本不符都视为没有缓存。
    public func load() -> ApplicationScanSnapshot? {
        guard let data = try? Data(contentsOf: fileURL),
              let archive = try? JSONDecoder().decode(ApplicationScanSnapshotArchive.self, from: data)
        else { return nil }
        return archive.snapshot()
    }

    /// 缓存只是展示加速；写入失败不影响本次扫描结果，下次打开会重新扫描。
    public func save(_ snapshot: ApplicationScanSnapshot) {
        guard let data = try? JSONEncoder().encode(ApplicationScanSnapshotArchive(snapshot: snapshot))
        else { return }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: fileURL, options: .atomic)
    }

    public func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
