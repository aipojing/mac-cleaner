import Foundation

public struct ApplicationCachesModule: CleanerModule {
    public let identifier = ModuleIdentifier.applicationCaches
    public let displayName = "应用缓存"
    public let description = "~/Library/Caches 应用缓存"

    private let home: String
    private let catalogStore: ApplicationCatalogStore
    private let identityProvider: any FileIdentityProviding
    private let deleter: Deleter

    public init(
        catalogStore: ApplicationCatalogStore? = nil,
        homeDirectory: URL? = nil,
        identityProvider: any FileIdentityProviding = POSIXFileIdentityProvider()
    ) {
        self.init(
            catalogStore: catalogStore,
            homeDirectory: homeDirectory,
            identityProvider: identityProvider,
            deleter: Deleter(
                policyCatalog: DeletionPolicyCatalog(home: homeDirectory?.path ?? DiskScanner.homeDirectory),
                identityProvider: identityProvider
            )
        )
    }

    init(
        catalogStore: ApplicationCatalogStore? = nil,
        homeDirectory: URL? = nil,
        identityProvider: any FileIdentityProviding = POSIXFileIdentityProvider(),
        deleter: Deleter
    ) {
        self.home = homeDirectory?.path ?? DiskScanner.homeDirectory
        if let catalogStore {
            self.catalogStore = catalogStore
        } else if homeDirectory != nil {
            self.catalogStore = ApplicationCatalogStore(roots: [
                (self.home as NSString).appendingPathComponent("Applications"),
            ])
        } else {
            self.catalogStore = ApplicationCatalogStore(homeDirectory: self.home)
        }
        self.identityProvider = identityProvider
        self.deleter = deleter
    }

    public var directorySizeRoots: [String] {
        [cacheRoot]
    }

    public func isAvailable() -> Bool {
        cacheRootIsRealDirectory
    }

    public func scan(context: ScanContext) async throws -> ScanResult {
        let start = Date()

        // 顺序型模块：整个元数据读取过程占用一个文件任务许可。
        return try await context.fileTaskLimiter.withPermit {
            let dirs = applicationCacheDirectories()
            let catalog = try await catalogStore.metadataCatalog()
            let resolver = ApplicationCacheAssociationResolver(catalog: catalog)
            let names = dirs.map { ($0 as NSString).lastPathComponent }
            let ownerships = resolver.resolve(cacheNames: names).ownerships

            var items: [CleanableItem] = []
            items.reserveCapacity(dirs.count)
            for (index, dir) in dirs.enumerated() {
                let measurement = try await context.directoryMeasurement(at: dir)
                let size = measurement.completed ? max(0, measurement.allocatedBytes) : 0
                let name = names[index]
                let presentation = Self.presentation(
                    for: ownerships[index],
                    cacheName: name,
                    catalog: catalog
                )
                var evidenceTags = ["application", "application-cache", "cache"]
                evidenceTags.append(contentsOf: presentation.evidenceTags)
                if !measurement.completed {
                    evidenceTags.append("size-incomplete")
                }

                items.append(CleanableItem(
                    path: dir,
                    displayName: presentation.displayName,
                    size: size,
                    category: .applicationCaches,
                    subcategory: name,
                    evidenceTags: evidenceTags
                ))
            }

            items.sort {
                $0.size == $1.size ? $0.path < $1.path : $0.size > $1.size
            }

            return ScanResult(
                module: .applicationCaches,
                items: await context.recordIdentities(of: items),
                scanDuration: Date().timeIntervalSince(start)
            )
        }
    }

    private var cacheRoot: String {
        (home as NSString).appendingPathComponent("Library/Caches")
    }

    /// 只枚举缓存根的真实直接子目录。符号链接不作为目录候选，避免将
    /// 根外目标引入测量或删除语义；目录内容的递归统计由共享快照完成。
    private func applicationCacheDirectories() -> [String] {
        guard cacheRootIsRealDirectory else { return [] }
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: cacheRoot, isDirectory: true),
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else { return [] }

        return urls.compactMap { url in
            guard let values = try? url.resourceValues(
                forKeys: [.isDirectoryKey, .isSymbolicLinkKey]
            ), values.isDirectory == true, values.isSymbolicLink != true else {
                return nil
            }
            return url.standardizedFileURL.path
        }.sorted()
    }

    private var cacheRootIsRealDirectory: Bool {
        guard let identity = try? identityProvider.identity(at: cacheRoot) else { return false }
        return identity.kind == .directory
    }

    public func clean(items: [CleanableItem], dryRun: Bool) async throws -> CleanupReport {
        // 应用缓存可能含用户数据（如第三方通讯应用的缓存），
        // 一律走废纸篓保证可恢复，不做永久删除。
        deleter.delete(items: items, module: .applicationCaches, dryRun: dryRun, useTrash: true)
    }

    private struct CachePresentation {
        let displayName: String
        let evidenceTags: [String]
    }

    private static func presentation(
        for ownership: ApplicationCacheOwnership,
        cacheName: String,
        catalog: InstalledApplicationCatalog
    ) -> CachePresentation {
        switch ownership {
        case .installed(let key, let evidence):
            return CachePresentation(
                displayName: catalog.byKey[key]?.name ?? cacheName,
                evidenceTags: [evidence, "installed-application"]
            )
        case .shared(_, let evidence):
            return CachePresentation(
                displayName: "\(cacheName)（归属不明确）",
                evidenceTags: [evidence, "shared-association"]
            )
        case .systemManaged(let evidence):
            return CachePresentation(
                displayName: "\(cacheName)（系统管理）",
                evidenceTags: [evidence, "system-managed"]
            )
        case .unknown:
            return CachePresentation(
                displayName: cacheName,
                evidenceTags: ["association-unknown", "unknown"]
            )
        }
    }
}
