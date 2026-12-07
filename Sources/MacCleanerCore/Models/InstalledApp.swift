import Foundation

public struct InstalledApp: Identifiable, Sendable, Hashable {
    public let id: UUID
    public let catalogKey: ApplicationCatalogKey
    public let name: String
    public let executableName: String?
    public let bundleID: String
    public let version: String
    public let path: String
    public let bundleSize: Int64
    public let iconPath: String?
    public let vendorToken: String?
    public let productToken: String?
    /// 扫描时记录的应用 bundle 身份。nil 表示无法验证身份，卸载执行会被拒绝。
    public let fileIdentity: FileIdentity?

    public init(
        name: String, bundleID: String, version: String,
        path: String, bundleSize: Int64, iconPath: String? = nil,
        fileIdentity: FileIdentity? = nil
    ) {
        let standardizedPath = (path as NSString).standardizingPath
        let tokens = Self.vendorProductTokens(bundleIdentifier: bundleID)
        self.init(
            id: UUID(),
            catalogKey: ApplicationCatalogKey(
                bundleIdentifier: bundleID,
                canonicalPath: standardizedPath
            ),
            name: name,
            executableName: nil,
            bundleID: bundleID,
            version: version,
            path: path,
            bundleSize: bundleSize,
            iconPath: iconPath,
            vendorToken: tokens.vendor,
            productToken: tokens.product,
            fileIdentity: fileIdentity
        )
    }

    public init(
        id: UUID = UUID(),
        catalogKey: ApplicationCatalogKey,
        name: String,
        executableName: String?,
        bundleID: String,
        version: String,
        path: String,
        bundleSize: Int64,
        iconPath: String?,
        vendorToken: String?,
        productToken: String?,
        fileIdentity: FileIdentity?
    ) {
        self.id = id
        self.catalogKey = catalogKey
        self.name = name
        self.executableName = executableName
        self.bundleID = bundleID
        self.version = version
        self.path = path
        self.bundleSize = bundleSize
        self.iconPath = iconPath
        self.vendorToken = vendorToken
        self.productToken = productToken
        self.fileIdentity = fileIdentity
    }

    /// 返回带指定身份的副本（同一 id）。
    public func withFileIdentity(_ identity: FileIdentity?) -> InstalledApp {
        InstalledApp(
            id: id, catalogKey: catalogKey,
            name: name, executableName: executableName,
            bundleID: bundleID, version: version,
            path: path, bundleSize: bundleSize, iconPath: iconPath,
            vendorToken: vendorToken, productToken: productToken,
            fileIdentity: identity
        )
    }

    static func vendorProductTokens(
        bundleIdentifier: String
    ) -> (vendor: String?, product: String?) {
        let components = bundleIdentifier
            .split(separator: ".")
            .map { String($0).lowercased() }
            .filter { !$0.isEmpty }
        guard let product = components.last else { return (nil, nil) }
        if components.count >= 3 {
            return (components[components.count - 2], product)
        }
        return (components.dropLast().last, product)
    }

    /// The organization component of a reverse-DNS identifier (`google` in
    /// `com.google.android.studio`), when it is not already the vendor token.
    static func organizationTokens(bundleIdentifier: String) -> [String] {
        let components = bundleIdentifier
            .split(separator: ".")
            .map { String($0).lowercased() }
            .filter { !$0.isEmpty }
        guard components.count >= 4,
              components[0].count <= 4,
              components[0].allSatisfy(\.isLetter),
              components[1].count >= 3
        else { return [] }
        return [components[1]]
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    public static func == (lhs: InstalledApp, rhs: InstalledApp) -> Bool {
        lhs.id == rhs.id
    }
}
