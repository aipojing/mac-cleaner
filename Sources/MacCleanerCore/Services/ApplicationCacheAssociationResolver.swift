import Foundation

public enum ApplicationCacheOwnership: Sendable, Equatable {
    case installed(ApplicationCatalogKey, evidence: String)
    case shared(Set<ApplicationCatalogKey>, evidence: String)
    case systemManaged(evidence: String)
    case unknown
}

public struct ApplicationCacheAssociationMetrics: Sendable, Equatable {
    public let indexedApplicationCount: Int
    public let resolvedCacheCount: Int
    public let dictionaryLookupCount: Int

    public init(
        indexedApplicationCount: Int,
        resolvedCacheCount: Int,
        dictionaryLookupCount: Int
    ) {
        self.indexedApplicationCount = indexedApplicationCount
        self.resolvedCacheCount = resolvedCacheCount
        self.dictionaryLookupCount = dictionaryLookupCount
    }
}

public struct ApplicationCacheAssociationBatch: Sendable, Equatable {
    public let ownerships: [ApplicationCacheOwnership]
    public let metrics: ApplicationCacheAssociationMetrics

    public init(
        ownerships: [ApplicationCacheOwnership],
        metrics: ApplicationCacheAssociationMetrics
    ) {
        self.ownerships = ownerships
        self.metrics = metrics
    }
}

/// 用一次性反向索引把 `~/Library/Caches` 的直接子目录归属到应用 catalog。
///
/// 匹配只接受精确规范化值或完整路径组件；不使用 substring，也不会为了
/// 每个缓存重新遍历应用数组。任一证据命中多个安装时返回 shared，避免把
/// 同 bundle 的多份安装或同名应用任意归给其中一个路径。
public struct ApplicationCacheAssociationResolver: Sendable {
    private static let stableLocale = Locale(identifier: "en_US_POSIX")
    private static let genericBoundaryTokens: Set<String> = [
        "app", "cache", "caches", "com", "helper", "ios", "mac", "net", "org", "service",
    ]

    private let indexedApplicationCount: Int
    private let bundleIdentifiers: [String: Set<ApplicationCatalogKey>]
    private let names: [String: Set<ApplicationCatalogKey>]
    private let executables: [String: Set<ApplicationCatalogKey>]
    private let vendorProducts: [String: [String: Set<ApplicationCatalogKey>]]

    public init(catalog: InstalledApplicationCatalog) {
        indexedApplicationCount = catalog.applications.count

        var bundleIdentifiers: [String: Set<ApplicationCatalogKey>] = [:]
        var names: [String: Set<ApplicationCatalogKey>] = [:]
        var executables: [String: Set<ApplicationCatalogKey>] = [:]
        var vendorProducts: [String: [String: Set<ApplicationCatalogKey>]] = [:]

        for app in catalog.applications {
            let key = app.catalogKey
            Self.insert(key, under: Self.normalized(app.bundleID), into: &bundleIdentifiers)
            Self.insert(key, under: Self.normalized(app.name), into: &names)
            if let executableName = app.executableName {
                Self.insert(key, under: Self.normalized(executableName), into: &executables)
            }

            guard let vendor = app.vendorToken.map(Self.normalized),
                  let product = app.productToken.map(Self.normalized),
                  Self.isEligibleBoundaryToken(vendor),
                  Self.isEligibleBoundaryToken(product)
            else { continue }
            vendorProducts[vendor, default: [:]][product, default: []].insert(key)
        }

        self.bundleIdentifiers = bundleIdentifiers
        self.names = names
        self.executables = executables
        self.vendorProducts = vendorProducts
    }

    public func resolve(cacheName: String) -> ApplicationCacheOwnership {
        resolveOne(cacheName: cacheName).ownership
    }

    public func resolve(cacheNames: [String]) -> ApplicationCacheAssociationBatch {
        var ownerships: [ApplicationCacheOwnership] = []
        ownerships.reserveCapacity(cacheNames.count)
        var lookupCount = 0
        for cacheName in cacheNames {
            let resolution = resolveOne(cacheName: cacheName)
            ownerships.append(resolution.ownership)
            lookupCount += resolution.lookupCount
        }
        return ApplicationCacheAssociationBatch(
            ownerships: ownerships,
            metrics: ApplicationCacheAssociationMetrics(
                indexedApplicationCount: indexedApplicationCount,
                resolvedCacheCount: cacheNames.count,
                dictionaryLookupCount: lookupCount
            )
        )
    }

    private func resolveOne(cacheName: String) -> (
        ownership: ApplicationCacheOwnership,
        lookupCount: Int
    ) {
        let normalizedName = Self.normalized(cacheName)

        // Apple 的系统命名空间是硬安全边界：即使第三方 catalog 元数据伪装成
        // 同名应用，也不能让系统管理缓存获得第三方应用归属。
        if Self.isAppleSystemNamespace(normalizedName) {
            return (.systemManaged(evidence: "association-system-prefix"), 0)
        }

        var lookupCount = 1
        if let match = Self.ownership(
            for: bundleIdentifiers[normalizedName],
            evidence: "association-bundle-id"
        ) {
            return (match, lookupCount)
        }

        lookupCount += 2
        let nameMatches = names[normalizedName] ?? []
        let executableMatches = executables[normalizedName] ?? []
        let exactMatches = nameMatches.union(executableMatches)
        let exactEvidence: String
        if !nameMatches.isEmpty, !executableMatches.isEmpty {
            exactEvidence = "association-name-or-executable"
        } else if !nameMatches.isEmpty {
            exactEvidence = "association-name"
        } else {
            exactEvidence = "association-executable"
        }
        if let match = Self.ownership(for: exactMatches, evidence: exactEvidence) {
            return (match, lookupCount)
        }

        let components = Self.boundaryComponents(in: normalizedName)
        var boundaryMatches: Set<ApplicationCatalogKey> = []
        for index in components.indices.dropLast() {
            let vendor = components[index]
            let product = components[components.index(after: index)]
            guard Self.isEligibleBoundaryToken(vendor),
                  Self.isEligibleBoundaryToken(product)
            else { continue }
            lookupCount += 1
            guard let products = vendorProducts[vendor] else { continue }
            lookupCount += 1
            boundaryMatches.formUnion(products[product] ?? [])
        }
        if let match = Self.ownership(
            for: boundaryMatches,
            evidence: "association-vendor-product"
        ) {
            return (match, lookupCount)
        }

        return (.unknown, lookupCount)
    }

    private static func ownership(
        for keys: Set<ApplicationCatalogKey>?,
        evidence: String
    ) -> ApplicationCacheOwnership? {
        guard let keys, !keys.isEmpty else { return nil }
        guard keys.count == 1, let key = keys.first else {
            return .shared(keys, evidence: evidence)
        }
        return .installed(key, evidence: evidence)
    }

    private static func insert(
        _ key: ApplicationCatalogKey,
        under value: String,
        into index: inout [String: Set<ApplicationCatalogKey>]
    ) {
        guard !value.isEmpty else { return }
        index[value, default: []].insert(key)
    }

    private static func normalized(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .folding(
                options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                locale: stableLocale
            )
            .lowercased(with: stableLocale)
    }

    private static func boundaryComponents(in value: String) -> [String] {
        let components = value.unicodeScalars.split { scalar in
            !CharacterSet.alphanumerics.contains(scalar)
        }
        return components.map { String(String.UnicodeScalarView($0)) }
    }

    private static func isEligibleBoundaryToken(_ token: String) -> Bool {
        let scalars = token.unicodeScalars
        let minimumLength = scalars.contains { !$0.isASCII } ? 2 : 3
        guard scalars.count >= minimumLength,
              token.unicodeScalars.contains(where: CharacterSet.letters.contains),
              !genericBoundaryTokens.contains(token)
        else { return false }
        return true
    }

    private static func isAppleSystemNamespace(_ value: String) -> Bool {
        value == "com.apple" || value.hasPrefix("com.apple.")
    }
}
