import Foundation

public struct DeveloperCachesModule: CleanerModule {
    public let identifier = ModuleIdentifier.developerCaches
    public let displayName = "开发者缓存"
    public let description = "Gradle/Maven/npm/Yarn/pnpm/CocoaPods/Homebrew/Cargo/Go/pip/uv/SwiftPM 缓存"

    private let scanner = DiskScanner()
    private let home: String
    private let homebrewCellarPaths: [String]
    private let identityProvider: any FileIdentityProviding
    private let shell: any ShellExecutor

    /// - Parameter shell: 外部命令执行器（`go env` / `go clean`）。nil 时：
    ///   使用真实主目录则为 `ProcessRunner`；使用替代主目录（隔离运行）则
    ///   一律按命令不可用处理，避免真实命令读到真实主目录的环境。
    public init(
        homeDirectory: URL? = nil,
        homebrewCellarPaths: [String] = ["/usr/local/Cellar", "/opt/homebrew/Cellar"],
        identityProvider: any FileIdentityProviding = POSIXFileIdentityProvider(),
        shell: (any ShellExecutor)? = nil
    ) {
        self.home = homeDirectory?.path ?? DiskScanner.homeDirectory
        self.homebrewCellarPaths = homebrewCellarPaths
        self.identityProvider = identityProvider
        self.shell = shell ?? (homeDirectory == nil ? ProcessRunner() : UnavailableShellExecutor())
    }

    private var goModuleCache: GoModuleCache {
        GoModuleCache(home: home, shell: shell, identityProvider: identityProvider)
    }

    public var directorySizeRoots: [String] {
        var roots = [
            "\(home)/.gradle/daemon",
            "\(home)/.m2/repository",
            "\(home)/.npm",
            "\(home)/Library/Caches/Yarn",
            "\(home)/Library/pnpm/store",
            "\(home)/.local/share/pnpm/store",
            "\(home)/Library/Caches/pnpm",
            "\(home)/.cocoapods/repos",
            "\(home)/.pub-cache/hosted",
            "\(home)/.pub-cache/hosted-hashes",
            "\(home)/.pub-cache/git",
            "\(home)/Library/Caches/Homebrew",
            "\(home)/.cargo/registry/cache",
            "\(home)/.cargo/registry/src",
            "\(home)/.cargo/git/db",
            "\(home)/Library/Caches/go-build",
            "\(home)/.cache/pip",
            "\(home)/Library/Caches/pip",
            "\(home)/.cache/uv",
            "\(home)/Library/Caches/org.swift.swiftpm",
            "\(home)/Library/org.swift.swiftpm",
        ]
        roots.append(contentsOf: gradleCacheDirectories())
        roots.append(contentsOf: gradleWrapperDirectories())
        roots.append(contentsOf: oldHomebrewVersionDirectories())
        // go env GOMODCACHE 需要异步执行，这里只声明默认位置；
        // 自定义位置在扫描时走回退测量。
        if scanner.directoryExists(at: goModuleCache.defaultPath) {
            roots.append(goModuleCache.defaultPath)
        }
        return roots
    }

    public func isAvailable() -> Bool {
        let paths = [
            "\(home)/.gradle",
            "\(home)/.m2",
            "\(home)/.npm",
            "\(home)/Library/Caches/Yarn",
            "\(home)/Library/pnpm/store",
            "\(home)/.local/share/pnpm/store",
            "\(home)/.cocoapods",
            "\(home)/.pub-cache",
            "\(home)/.cargo",
            "\(home)/go",
            "\(home)/.cache/pip",
            "\(home)/.cache/uv",
            "\(home)/Library/Caches/org.swift.swiftpm",
        ] + homebrewCellarPaths
        return paths.contains { scanner.directoryExists(at: $0) }
    }

    public func scan(context: ScanContext) async throws -> ScanResult {
        let start = Date()
        let limiter = context.fileTaskLimiter

        let outcomes = await withTaskGroup(of: SubscanOutcome.self) { group in
            for subscan in subscans {
                group.addTask {
                    await SubscanSupport.run(root: subscan.root, limiter: limiter) {
                        try await subscan.run(context)
                    }
                }
            }
            var all: [SubscanOutcome] = []
            for await outcome in group {
                all.append(outcome)
            }
            return all
        }

        // 任一子扫描被取消时传播取消，不输出残缺结果；其他错误已记入 issues。
        let merged = try SubscanSupport.combine(outcomes)

        return ScanResult(
            module: .developerCaches,
            items: await context.recordIdentities(of: merged.items),
            scanDuration: Date().timeIntervalSince(start),
            issues: merged.issues.sorted { $0.path < $1.path }
        )
    }

    public func clean(items: [CleanableItem], dryRun: Bool) async throws -> CleanupReport {
        let goItems = items.filter { $0.evidenceTags.contains(GoModuleCache.evidenceTag) }
        let otherItems = items.filter { !$0.evidenceTags.contains(GoModuleCache.evidenceTag) }
        var reports = [
            Deleter(policyCatalog: DeletionPolicyCatalog(home: home), identityProvider: identityProvider)
                .delete(items: otherItems, module: .developerCaches, dryRun: dryRun, useTrash: false),
        ]
        for item in goItems {
            reports.append(await goModuleCache.clean(item, dryRun: dryRun))
        }
        return CleanupReport(
            module: .developerCaches,
            deletedItems: reports.flatMap(\.deletedItems),
            failedItems: reports.flatMap(\.failedItems),
            dryRun: dryRun
        )
    }

    // MARK: - 子扫描

    private struct Subscan: Sendable {
        let root: String
        let run: @Sendable (ScanContext) async throws -> SubscanOutcome
    }

    /// 固定路径的缓存目录：存在且大小大于 0 时产出一条。
    private struct CacheTarget: Sendable {
        let path: String
        let displayName: String
        let subcategory: String
    }

    private var subscans: [Subscan] {
        [
            Subscan(root: "\(home)/.gradle") { try await self.scanGradle(context: $0) },
            Subscan(root: "\(home)/Library/Caches/Homebrew") { try await self.scanHomebrew(context: $0) },
            Subscan(root: goModuleCache.defaultPath) { try await self.scanGo(context: $0) },
        ] + fixedTargetGroups.map { targets in
            Subscan(root: targets[0].path) { try await self.scan(targets, context: $0) }
        }
    }

    /// 每组一个子扫描（与原先按工具划分的并发粒度一致）。
    private var fixedTargetGroups: [[CacheTarget]] {
        [
            [CacheTarget(path: "\(home)/.m2/repository", displayName: "Maven 本地仓库", subcategory: "maven")],
            [CacheTarget(path: "\(home)/.npm", displayName: "npm 缓存", subcategory: "npm")],
            [CacheTarget(path: "\(home)/Library/Caches/Yarn", displayName: "Yarn 缓存", subcategory: "yarn")],
            [
                // ~/Library/pnpm 是 PNPM_HOME（含 pnpm 自身与全局包），只有 store 子目录是缓存
                CacheTarget(path: "\(home)/Library/pnpm/store", displayName: "pnpm store", subcategory: "pnpm"),
                CacheTarget(path: "\(home)/.local/share/pnpm/store", displayName: "pnpm store", subcategory: "pnpm"),
                CacheTarget(path: "\(home)/Library/Caches/pnpm", displayName: "pnpm 缓存", subcategory: "pnpm"),
            ],
            // ~/.cocoapods 下只有 repos（spec 仓库克隆）是可重建缓存
            [CacheTarget(path: "\(home)/.cocoapods/repos", displayName: "CocoaPods 缓存", subcategory: "cocoapods")],
            // ~/.pub-cache 的 bin 与 global_packages 是全局激活的工具，不属于缓存
            ["hosted", "hosted-hashes", "git"].map {
                CacheTarget(path: "\(home)/.pub-cache/\($0)", displayName: "Dart/Flutter pub 缓存 (\($0))", subcategory: "pub")
            },
            [
                CacheTarget(path: "\(home)/.cargo/registry/cache", displayName: "Cargo registry 缓存", subcategory: "cargo"),
                CacheTarget(path: "\(home)/.cargo/registry/src", displayName: "Cargo registry 源码", subcategory: "cargo"),
                CacheTarget(path: "\(home)/.cargo/git/db", displayName: "Cargo git 依赖", subcategory: "cargo"),
            ],
            [
                CacheTarget(path: "\(home)/.cache/pip", displayName: "pip 下载缓存", subcategory: "pip"),
                CacheTarget(path: "\(home)/Library/Caches/pip", displayName: "pip 下载缓存 (macOS)", subcategory: "pip"),
            ],
            [CacheTarget(path: "\(home)/.cache/uv", displayName: "uv 缓存", subcategory: "uv")],
            [
                CacheTarget(path: "\(home)/Library/Caches/org.swift.swiftpm", displayName: "SwiftPM 缓存", subcategory: "swiftpm"),
                CacheTarget(path: "\(home)/Library/org.swift.swiftpm", displayName: "SwiftPM 数据", subcategory: "swiftpm"),
            ],
        ]
    }

    private func scan(_ targets: [CacheTarget], context: ScanContext) async throws -> SubscanOutcome {
        try await SubscanSupport.measuredItems(targets.map(\.path), context: context) { path, size in
            guard let target = targets.first(where: { $0.path == path }) else { return nil }
            return cacheItem(path: path, displayName: target.displayName, size: size, subcategory: target.subcategory)
        }
    }

    private func cacheItem(
        path: String,
        displayName: String,
        size: Int64,
        subcategory: String,
        extraTags: [String] = []
    ) -> CleanableItem {
        CleanableItem(
            path: path,
            displayName: displayName,
            size: size,
            category: .developerCaches,
            subcategory: subcategory,
            evidenceTags: ["cache", "developer-tool", subcategory] + extraTags
        )
    }

    // MARK: - Gradle

    private func scanGradle(context: ScanContext) async throws -> SubscanOutcome {
        let gradlePath = "\(home)/.gradle"
        guard scanner.directoryExists(at: gradlePath) else { return SubscanOutcome() }
        let listingIssues = ["\(gradlePath)/caches", "\(gradlePath)/wrapper/dists"]
            .compactMap(SubscanSupport.listingIssue(at:))

        let caches = try await SubscanSupport.measuredItems(gradleCacheDirectories(), context: context) { dir, size in
            cacheItem(path: dir, displayName: "Gradle caches/\((dir as NSString).lastPathComponent)", size: size, subcategory: "gradle")
        }
        let daemon = try await SubscanSupport.measuredItems(["\(gradlePath)/daemon"], context: context) { dir, size in
            cacheItem(path: dir, displayName: "Gradle daemon 日志", size: size, subcategory: "gradle")
        }
        let wrappers = try await SubscanSupport.measuredItems(gradleWrapperDirectories(), context: context) { dir, size in
            cacheItem(path: dir, displayName: "Gradle wrapper/\((dir as NSString).lastPathComponent)", size: size, subcategory: "gradle")
        }
        return SubscanOutcome(issues: listingIssues).appending(caches).appending(daemon).appending(wrappers)
    }

    private func gradleCacheDirectories() -> [String] {
        scanner.subdirectories(at: "\(home)/.gradle/caches")
            .filter {
                let name = ($0 as NSString).lastPathComponent
                return !GradleVersion.isSharedDirectory(name) && name != "modules-2"
            }
    }

    private func gradleWrapperDirectories() -> [String] {
        scanner.subdirectories(at: "\(home)/.gradle/wrapper/dists")
    }

    // MARK: - Homebrew

    private func scanHomebrew(context: ScanContext) async throws -> SubscanOutcome {
        // 下载缓存（Taps 是 tap 元数据仓库，不是缓存，不能删）
        let downloads = try await SubscanSupport.measuredItems(
            ["\(home)/Library/Caches/Homebrew"], context: context
        ) { path, size in
            cacheItem(path: path, displayName: "Homebrew Homebrew", size: size, subcategory: "homebrew")
        }

        // 旧版本：Cellar 中 opt 链接未指向的版本目录
        let listingIssues = homebrewCellarPaths.compactMap(SubscanSupport.listingIssue(at:))
        let oldVersions = try await SubscanSupport.measuredItems(oldHomebrewVersionDirectories(), context: context) { dir, size in
            let formula = ((dir as NSString).deletingLastPathComponent as NSString).lastPathComponent
            let version = (dir as NSString).lastPathComponent
            return cacheItem(path: dir, displayName: "Homebrew \(formula) (\(version))", size: size, subcategory: "homebrew")
        }
        return downloads.appending(SubscanOutcome(issues: listingIssues)).appending(oldVersions)
    }

    private func oldHomebrewVersionDirectories() -> [String] {
        HomebrewOldVersions.candidates(cellarPaths: homebrewCellarPaths, scanner: scanner)
    }

    // MARK: - Go

    private func scanGo(context: ScanContext) async throws -> SubscanOutcome {
        // 模块缓存整目录一条：下载缓存（cache/）与解压后的模块都在其中
        let moduleCachePath = await goModuleCache.resolvedPath()
        // 位置不安全（例如 GOMODCACHE 指向主目录）时不产出条目，只记一条问题
        var unsafeIssues: [ScanIssue] = []
        if scanner.directoryExists(at: moduleCachePath),
           let reason = goModuleCache.unsafeReason(for: moduleCachePath) {
            unsafeIssues.append(ScanIssue(path: moduleCachePath, reason: .unsafeLocation, message: "\(reason)，未列入清理候选"))
        }
        let safePaths = unsafeIssues.isEmpty ? [moduleCachePath] : []
        let moduleCache = try await SubscanSupport.measuredItems(safePaths, context: context) { path, size in
            cacheItem(
                path: path, displayName: "Go 模块缓存", size: size,
                subcategory: "go", extraTags: [GoModuleCache.evidenceTag]
            )
        }
        let buildCache = try await SubscanSupport.measuredItems(
            ["\(home)/Library/Caches/go-build"], context: context
        ) { path, size in
            cacheItem(path: path, displayName: "Go 构建缓存", size: size, subcategory: "go")
        }
        return SubscanOutcome(issues: unsafeIssues).appending(moduleCache).appending(buildCache)
    }
}
