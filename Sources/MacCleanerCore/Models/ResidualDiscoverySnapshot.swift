import Foundation

public struct ResidualRootSignature: Sendable, Hashable, Codable {
    public let path: String
    public let exists: Bool
    public let modificationNanoseconds: Int64
    public let device: UInt64?
    public let inode: UInt64?

    public init(
        path: String,
        exists: Bool,
        modificationNanoseconds: Int64,
        device: UInt64? = nil,
        inode: UInt64? = nil
    ) {
        self.path = path
        self.exists = exists
        self.modificationNanoseconds = modificationNanoseconds
        self.device = device
        self.inode = inode
    }
}

public enum ResidualCandidateDepth: String, Sendable, Codable {
    case direct
    case vendorProduct
}

public enum ResidualLaunchPlistState: String, Sendable, Codable {
    case notApplicable
    case parsed
    case unreadable
    case invalid
}

public struct ResidualLaunchMetadata: Sendable, Equatable, Codable {
    public let label: String?
    public let program: String?
    public let programArguments: [String]

    public init(label: String?, program: String?, programArguments: [String]) {
        self.label = label
        self.program = program
        self.programArguments = programArguments
    }
}

/// 标准残留根浅层枚举得到的不可变事实。事实可以没有归属；归属结果另存于
/// `residualsByApplicationKey`，避免页面切换时再次访问文件系统。
public struct ResidualCandidateFact: Sendable, Equatable {
    public let root: ApplicationAssociationRoot
    public let path: String
    public let name: String
    public let isDirectory: Bool
    public let depth: ResidualCandidateDepth
    public let launchPlistState: ResidualLaunchPlistState
    public let launchMetadata: ResidualLaunchMetadata?

    public init(
        root: ApplicationAssociationRoot,
        path: String,
        name: String,
        isDirectory: Bool,
        depth: ResidualCandidateDepth,
        launchPlistState: ResidualLaunchPlistState = .notApplicable,
        launchMetadata: ResidualLaunchMetadata? = nil
    ) {
        self.root = root
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
        self.depth = depth
        self.launchPlistState = launchPlistState
        self.launchMetadata = launchMetadata
    }
}

public struct ResidualDiscoveryEnumerationMetrics: Sendable, Equatable {
    public let rootEnumerationCounts: [ApplicationAssociationRoot: Int]
    public let vendorEnumerationCounts: [ApplicationAssociationRoot: Int]
    public let launchPlistParseCount: Int
    public let launchAppPathLookupCount: Int
    public let candidateAssociationCount: Int
    public let plannedTraversalRootCount: Int
    public let rulePathProbeCount: Int
    public let physicalObjectAggregationCount: Int
    public let bootstrapSummaryItemScanCount: Int
    public let publicationItemAggregationCount: Int

    public init(
        rootEnumerationCounts: [ApplicationAssociationRoot: Int],
        vendorEnumerationCounts: [ApplicationAssociationRoot: Int],
        launchPlistParseCount: Int,
        launchAppPathLookupCount: Int = 0,
        candidateAssociationCount: Int,
        plannedTraversalRootCount: Int,
        rulePathProbeCount: Int = 0,
        physicalObjectAggregationCount: Int = 0,
        bootstrapSummaryItemScanCount: Int = 0,
        publicationItemAggregationCount: Int = 0
    ) {
        self.rootEnumerationCounts = rootEnumerationCounts
        self.vendorEnumerationCounts = vendorEnumerationCounts
        self.launchPlistParseCount = launchPlistParseCount
        self.launchAppPathLookupCount = launchAppPathLookupCount
        self.candidateAssociationCount = candidateAssociationCount
        self.plannedTraversalRootCount = plannedTraversalRootCount
        self.rulePathProbeCount = rulePathProbeCount
        self.physicalObjectAggregationCount = physicalObjectAggregationCount
        self.bootstrapSummaryItemScanCount = bootstrapSummaryItemScanCount
        self.publicationItemAggregationCount = publicationItemAggregationCount
    }
}

public enum ResidualDiscoveryDiagnosticReason: String, Sendable, Codable {
    case unreadableRoot
    case unreadableVendorDirectory
    case unreadableLaunchPlist
    case invalidLaunchPlist
    case measurementUnavailable
    case unreadableRulePath
}

public struct ResidualDiscoveryDiagnostic: Sendable, Equatable, Codable {
    public let path: String
    public let reason: ResidualDiscoveryDiagnosticReason
    public let detail: String

    public init(path: String, reason: ResidualDiscoveryDiagnosticReason, detail: String) {
        self.path = path
        self.reason = reason
        self.detail = detail
    }
}

public struct ResidualDiscoverySnapshot: Sendable {
    public let residualsByApplicationKey: [ApplicationCatalogKey: AppResidualFiles]
    public let rootSignatures: [ApplicationAssociationRoot: ResidualRootSignature]
    public let vendorSignatures: [ResidualRootSignature]
    public let catalogGeneration: UUID
    public let scannedAt: Date
    public let enumerationMetrics: ResidualDiscoveryEnumerationMetrics
    public let candidateFacts: [ResidualCandidateFact]
    public let diagnostics: [ResidualDiscoveryDiagnostic]

    public init(
        residualsByApplicationKey: [ApplicationCatalogKey: AppResidualFiles],
        rootSignatures: [ApplicationAssociationRoot: ResidualRootSignature],
        catalogGeneration: UUID,
        scannedAt: Date,
        enumerationMetrics: ResidualDiscoveryEnumerationMetrics,
        candidateFacts: [ResidualCandidateFact],
        diagnostics: [ResidualDiscoveryDiagnostic]
    ) {
        self.residualsByApplicationKey = residualsByApplicationKey
        self.rootSignatures = rootSignatures
        self.vendorSignatures = []
        self.catalogGeneration = catalogGeneration
        self.scannedAt = scannedAt
        self.enumerationMetrics = enumerationMetrics
        self.candidateFacts = candidateFacts
        self.diagnostics = diagnostics
    }

    init(
        residualsByApplicationKey: [ApplicationCatalogKey: AppResidualFiles],
        rootSignatures: [ApplicationAssociationRoot: ResidualRootSignature],
        vendorSignatures: [ResidualRootSignature],
        catalogGeneration: UUID,
        scannedAt: Date,
        enumerationMetrics: ResidualDiscoveryEnumerationMetrics,
        candidateFacts: [ResidualCandidateFact],
        diagnostics: [ResidualDiscoveryDiagnostic]
    ) {
        self.residualsByApplicationKey = residualsByApplicationKey
        self.rootSignatures = rootSignatures
        self.vendorSignatures = vendorSignatures
        self.catalogGeneration = catalogGeneration
        self.scannedAt = scannedAt
        self.enumerationMetrics = enumerationMetrics
        self.candidateFacts = candidateFacts
        self.diagnostics = diagnostics
    }

    public func residuals(for applicationKey: ApplicationCatalogKey) -> AppResidualFiles {
        residualsByApplicationKey[applicationKey] ?? AppResidualFiles(groups: [])
    }

    public func residuals(for application: InstalledApp) -> AppResidualFiles {
        residuals(for: application.catalogKey)
    }
}
