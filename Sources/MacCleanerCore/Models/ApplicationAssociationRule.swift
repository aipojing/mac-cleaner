import Foundation

public enum ApplicationAssociationRoot: String, Codable, CaseIterable, Sendable {
    case applicationSupport
    case caches
    case logs
    case preferences
    case launchAgents
    case launchDaemons
    case savedApplicationState
    case containers
    case groupContainers
    case applicationScripts
    case httpStorages
    case webKit
    case userDiagnosticReports
    case systemDiagnosticReports
}

public enum ResidualOwnership: String, Codable, Sendable {
    case exclusive
    case shared
    case heuristic
    case unknown
}

public struct ApplicationAssociationPathRule: Codable, Sendable, Equatable {
    public let root: ApplicationAssociationRoot
    public let template: String
    public let ownership: ResidualOwnership

    public init(
        root: ApplicationAssociationRoot,
        template: String,
        ownership: ResidualOwnership
    ) {
        self.root = root
        self.template = template
        self.ownership = ownership
    }
}

public struct ApplicationAssociationApplicationRule: Codable, Sendable, Equatable {
    public let bundleIdentifier: String
    public let aliases: [String]
    public let paths: [ApplicationAssociationPathRule]

    public init(
        bundleIdentifier: String,
        aliases: [String],
        paths: [ApplicationAssociationPathRule]
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.aliases = aliases
        self.paths = paths
    }
}

public enum ApplicationAssociationRuleDiagnosticReason: String, Codable, Sendable, Equatable {
    case invalidDocument
    case unsupportedVersion
    case unknownField
    case invalidApplication
    case invalidPath
    case conflictingRule
    case unsafeExpansion
    case missingRoot
}

public enum ApplicationAssociationRuleDiagnosticSeverity: String, Codable, Sendable {
    case fatal
    case recoverable
}

public enum ApplicationAssociationRuleDiagnosticScope: String, Codable, Sendable {
    case document
    case application
    case path
    case expansion
}

public struct ApplicationAssociationRuleDiagnostic: Codable, Sendable, Equatable {
    public let location: String
    public let reason: ApplicationAssociationRuleDiagnosticReason
    public let severity: ApplicationAssociationRuleDiagnosticSeverity
    public let scope: ApplicationAssociationRuleDiagnosticScope
    public let detail: String

    public init(
        location: String,
        reason: ApplicationAssociationRuleDiagnosticReason,
        severity: ApplicationAssociationRuleDiagnosticSeverity,
        scope: ApplicationAssociationRuleDiagnosticScope,
        detail: String
    ) {
        self.location = location
        self.reason = reason
        self.severity = severity
        self.scope = scope
        self.detail = detail
    }
}

public struct ResolvedApplicationAssociationPath: Sendable, Equatable {
    public let applicationKey: ApplicationCatalogKey
    public let path: String
    public let ownership: ResidualOwnership
    public let root: ApplicationAssociationRoot

    public init(
        applicationKey: ApplicationCatalogKey,
        path: String,
        ownership: ResidualOwnership,
        root: ApplicationAssociationRoot
    ) {
        self.applicationKey = applicationKey
        self.path = path
        self.ownership = ownership
        self.root = root
    }
}

public struct ApplicationAssociationResolution: Sendable {
    public let paths: [ResolvedApplicationAssociationPath]
    public let diagnostics: [ApplicationAssociationRuleDiagnostic]

    public init(
        paths: [ResolvedApplicationAssociationPath],
        diagnostics: [ApplicationAssociationRuleDiagnostic]
    ) {
        self.paths = paths
        self.diagnostics = diagnostics
    }
}
