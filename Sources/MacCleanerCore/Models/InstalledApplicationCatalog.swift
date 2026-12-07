import Foundation

public struct ApplicationCatalogKey: Hashable, Sendable, Codable {
    public let bundleIdentifier: String
    public let canonicalPath: String

    public init(bundleIdentifier: String, canonicalPath: String) {
        self.bundleIdentifier = bundleIdentifier
        self.canonicalPath = canonicalPath
    }
}

public enum ApplicationCatalogDiagnosticReason: String, Sendable, Codable {
    case unreadableRoot
    case outsideConfiguredRoot
    case unreadableInfoPlist
    case invalidInfoPlist
    case missingBundleIdentifier
    case missingFileIdentity
    case sizeUnavailable
}

public struct ApplicationCatalogDiagnostic: Sendable, Codable, Equatable {
    public let path: String
    public let reason: ApplicationCatalogDiagnosticReason
    public let detail: String

    public init(
        path: String,
        reason: ApplicationCatalogDiagnosticReason,
        detail: String = ""
    ) {
        self.path = path
        self.reason = reason
        self.detail = detail
    }
}

public struct InstalledApplicationCatalog: Sendable {
    public let generation: UUID
    public let applications: [InstalledApp]
    public let byKey: [ApplicationCatalogKey: InstalledApp]
    public let byBundleIdentifier: [String: [ApplicationCatalogKey]]
    public let byNormalizedName: [String: [ApplicationCatalogKey]]
    public let byExecutableName: [String: [ApplicationCatalogKey]]
    public let byVendorProductToken: [String: [ApplicationCatalogKey]]
    public let diagnostics: [ApplicationCatalogDiagnostic]

    public init(
        generation: UUID = UUID(),
        applications: [InstalledApp],
        diagnostics: [ApplicationCatalogDiagnostic] = []
    ) {
        self.generation = generation
        self.applications = applications
        self.byKey = Dictionary(uniqueKeysWithValues: applications.map { ($0.catalogKey, $0) })
        self.byBundleIdentifier = Self.index(applications) { [$0.bundleID] }
        self.byNormalizedName = Self.index(applications) { [Self.normalizedToken($0.name)] }
        self.byExecutableName = Self.index(applications) {
            $0.executableName.map { [Self.normalizedToken($0)] } ?? []
        }
        self.byVendorProductToken = Self.index(applications) { app in
            [app.vendorToken, app.productToken]
                .compactMap { $0 }
                .map(Self.normalizedToken)
        }
        self.diagnostics = diagnostics
    }

    public static func normalizedToken(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .lowercased()
    }

    private static func index(
        _ applications: [InstalledApp],
        keys: (InstalledApp) -> [String]
    ) -> [String: [ApplicationCatalogKey]] {
        var result: [String: [ApplicationCatalogKey]] = [:]
        for app in applications {
            for key in Set(keys(app).filter { !$0.isEmpty }) {
                result[key, default: []].append(app.catalogKey)
            }
        }
        return result
    }
}
