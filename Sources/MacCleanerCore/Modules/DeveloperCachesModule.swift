import Foundation

public struct DeveloperCachesModule: CleanerModule {
    public let identifier = ModuleIdentifier.developerCaches
    public let displayName = "开发者缓存"
    public let description = "Gradle/Maven/npm/Yarn/pnpm/CocoaPods/Homebrew/Cargo/Go/pip/SwiftPM 缓存"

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
            "\(home)/.cocoapods",
            "\(home)/.pub-cache",
            "\(home)/Library/Caches/Homebrew",
            "\(home)/.cargo/registry/cache",
            "\(home)/.cargo/registry/src",
            "\(home)/.cargo/git/db",
            "\(home)/Library/Caches/go-build",
            "\(home)/.cache/pip",
            "\(home)/Library/Caches/pip",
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
            "\(home)/Library/Caches/org.swift.swiftpm",
        ] + homebrewCellarPaths
        return paths.contains { scanner.directoryExists(at: $0) }
    }

    public func scan(context: ScanContext) async throws -> ScanResult {
        let start = Date()
        let limiter = context.fileTaskLimiter

        let items = await withTaskGroup(of: [CleanableItem].self) { group in
            group.addTask { (try? await limiter.withPermit { try await self.scanGradle(context: context) }) ?? [] }
            group.addTask { (try? await limiter.withPermit { try await self.scanMaven(context: context) }) ?? [] }
            group.addTask { (try? await limiter.withPermit { try await self.scanNpm(context: context) }) ?? [] }
            group.addTask { (try? await limiter.withPermit { try await self.scanYarn(context: context) }) ?? [] }
            group.addTask { (try? await limiter.withPermit { try await self.scanPnpm(context: context) }) ?? [] }
            group.addTask { (try? await limiter.withPermit { try await self.scanCocoaPods(context: context) }) ?? [] }
            group.addTask { (try? await limiter.withPermit { try await self.scanPubCache(context: context) }) ?? [] }
            group.addTask { (try? await limiter.withPermit { try await self.scanHomebrew(context: context) }) ?? [] }
            group.addTask { (try? await limiter.withPermit { try await self.scanCargo(context: context) }) ?? [] }
            group.addTask { (try? await limiter.withPermit { try await self.scanGo(context: context) }) ?? [] }
            group.addTask { (try? await limiter.withPermit { try await self.scanPip(context: context) }) ?? [] }
            group.addTask { (try? await limiter.withPermit { try await self.scanSwiftPM(context: context) }) ?? [] }

            var all: [CleanableItem] = []
            for await batch in group {
                all.append(contentsOf: batch)
            }
            return all
        }

        // 取消时子任务返回空结果；此处传播取消，不输出残缺结果。
        try Task.checkCancellation()

        return ScanResult(
            module: .developerCaches,
            items: await context.recordIdentities(of: items),
            scanDuration: Date().timeIntervalSince(start)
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

    // MARK: - Gradle

    private func scanGradle(context: ScanContext) async throws -> [CleanableItem] {
        var items: [CleanableItem] = []
        let gradlePath = "\(home)/.gradle"
        guard scanner.directoryExists(at: gradlePath) else { return items }

        let cachesPath = "\(gradlePath)/caches"
        if scanner.directoryExists(at: cachesPath) {
            for dir in gradleCacheDirectories() {
                let name = (dir as NSString).lastPathComponent
                let size = try await context.directoryMeasurement(at: dir).allocatedBytes
                guard size > 0 else { continue }

                items.append(CleanableItem(
                    path: dir,
                    displayName: "Gradle caches/\(name)",
                    size: size,
                    category: .developerCaches,
                    subcategory: "gradle",
                    evidenceTags: ["cache", "developer-tool", "gradle"]
                ))
            }
        }

        let daemonPath = "\(gradlePath)/daemon"
        if scanner.directoryExists(at: daemonPath) {
            let size = try await context.directoryMeasurement(at: daemonPath).allocatedBytes
            if size > 0 {
                items.append(CleanableItem(
                    path: daemonPath,
                    displayName: "Gradle daemon 日志",
                    size: size,
                    category: .developerCaches,
                    subcategory: "gradle",
                    evidenceTags: ["cache", "developer-tool", "gradle"]
                ))
            }
        }

        let wrapperPath = "\(gradlePath)/wrapper/dists"
        if scanner.directoryExists(at: wrapperPath) {
            for dir in gradleWrapperDirectories() {
                let name = (dir as NSString).lastPathComponent
                let size = try await context.directoryMeasurement(at: dir).allocatedBytes
                guard size > 0 else { continue }

                items.append(CleanableItem(
                    path: dir,
                    displayName: "Gradle wrapper/\(name)",
                    size: size,
                    category: .developerCaches,
                    subcategory: "gradle",
                    evidenceTags: ["cache", "developer-tool", "gradle"]
                ))
            }
        }

        return items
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

    private func scanMaven(context: ScanContext) async throws -> [CleanableItem] {
        let m2Path = "\(home)/.m2/repository"
        guard scanner.directoryExists(at: m2Path) else { return [] }
        let size = try await context.directoryMeasurement(at: m2Path).allocatedBytes
        guard size > 0 else { return [] }
        return [CleanableItem(
            path: m2Path, displayName: "Maven 本地仓库", size: size,
            category: .developerCaches, subcategory: "maven",
            evidenceTags: ["cache", "developer-tool", "maven"]
        )]
    }

    private func scanNpm(context: ScanContext) async throws -> [CleanableItem] {
        let npmPath = "\(home)/.npm"
        guard scanner.directoryExists(at: npmPath) else { return [] }
        let size = try await context.directoryMeasurement(at: npmPath).allocatedBytes
        guard size > 0 else { return [] }
        return [CleanableItem(
            path: npmPath, displayName: "npm 缓存", size: size,
            category: .developerCaches, subcategory: "npm",
            evidenceTags: ["cache", "developer-tool", "npm"]
        )]
    }

    private func scanYarn(context: ScanContext) async throws -> [CleanableItem] {
        let yarnPath = "\(home)/Library/Caches/Yarn"
        guard scanner.directoryExists(at: yarnPath) else { return [] }
        let size = try await context.directoryMeasurement(at: yarnPath).allocatedBytes
        guard size > 0 else { return [] }
        return [CleanableItem(
            path: yarnPath, displayName: "Yarn 缓存", size: size,
            category: .developerCaches, subcategory: "yarn",
            evidenceTags: ["cache", "developer-tool", "yarn"]
        )]
    }

    private func scanPnpm(context: ScanContext) async throws -> [CleanableItem] {
        var items: [CleanableItem] = []
        let paths = [
            // ~/Library/pnpm 是 PNPM_HOME（含 pnpm 自身与全局包），只有 store 子目录是缓存
            ("\(home)/Library/pnpm/store", "pnpm store"),
            ("\(home)/.local/share/pnpm/store", "pnpm store"),
            ("\(home)/Library/Caches/pnpm", "pnpm 缓存"),
        ]
        for (path, name) in paths {
            guard scanner.directoryExists(at: path) else { continue }
            let size = try await context.directoryMeasurement(at: path).allocatedBytes
            guard size > 0 else { continue }
            items.append(CleanableItem(
                path: path, displayName: name, size: size,
                category: .developerCaches, subcategory: "pnpm",
                evidenceTags: ["cache", "developer-tool", "pnpm"]
            ))
        }
        return items
    }

    private func scanCocoaPods(context: ScanContext) async throws -> [CleanableItem] {
        let podsPath = "\(home)/.cocoapods"
        guard scanner.directoryExists(at: podsPath) else { return [] }
        let size = try await context.directoryMeasurement(at: podsPath).allocatedBytes
        guard size > 0 else { return [] }
        return [CleanableItem(
            path: podsPath, displayName: "CocoaPods 缓存", size: size,
            category: .developerCaches, subcategory: "cocoapods",
            evidenceTags: ["cache", "developer-tool", "cocoapods"]
        )]
    }

    private func scanPubCache(context: ScanContext) async throws -> [CleanableItem] {
        let pubPath = "\(home)/.pub-cache"
        guard scanner.directoryExists(at: pubPath) else { return [] }
        let size = try await context.directoryMeasurement(at: pubPath).allocatedBytes
        guard size > 0 else { return [] }
        return [CleanableItem(
            path: pubPath, displayName: "Dart/Flutter pub 缓存", size: size,
            category: .developerCaches, subcategory: "pub",
            evidenceTags: ["cache", "developer-tool", "pub"]
        )]
    }

    // MARK: - Homebrew

    private func scanHomebrew(context: ScanContext) async throws -> [CleanableItem] {
        var items: [CleanableItem] = []

        // 下载缓存（Taps 是 tap 元数据仓库，不是缓存，不能删）
        let cachePaths = [
            "\(home)/Library/Caches/Homebrew",
        ]
        for cachePath in cachePaths {
            guard scanner.directoryExists(at: cachePath) else { continue }
            let size = try await context.directoryMeasurement(at: cachePath).allocatedBytes
            guard size > 0 else { continue }
            let name = (cachePath as NSString).lastPathComponent
            items.append(CleanableItem(
                path: cachePath, displayName: "Homebrew \(name)", size: size,
                category: .developerCaches, subcategory: "homebrew",
                evidenceTags: ["cache", "developer-tool", "homebrew"]
            ))
        }

        // 旧版本：扫描 Cellar 中非最新的版本目录
        for oldDir in oldHomebrewVersionDirectories() {
            let size = try await context.directoryMeasurement(at: oldDir).allocatedBytes
            guard size > 0 else { continue }
            let formulaDir = (oldDir as NSString).deletingLastPathComponent
            let formula = (formulaDir as NSString).lastPathComponent
            let version = (oldDir as NSString).lastPathComponent
            items.append(CleanableItem(
                path: oldDir,
                displayName: "Homebrew \(formula) (\(version))",
                size: size,
                category: .developerCaches, subcategory: "homebrew",
                evidenceTags: ["cache", "developer-tool", "homebrew"]
            ))
        }

        return items
    }

    private func oldHomebrewVersionDirectories() -> [String] {
        homebrewCellarPaths.flatMap { cellarPath in
            scanner.subdirectories(at: cellarPath).flatMap { formulaDir in
                let versions = scanner.subdirectories(at: formulaDir)
                    .sorted { lhs, rhs in
                        let lv = (lhs as NSString).lastPathComponent
                        let rv = (rhs as NSString).lastPathComponent
                        return lv.compare(rv, options: .numeric) == .orderedAscending
                    }
                return Array(versions.dropLast())
            }
        }
    }

    // MARK: - Cargo (Rust)

    private func scanCargo(context: ScanContext) async throws -> [CleanableItem] {
        var items: [CleanableItem] = []
        let cargoPath = "\(home)/.cargo"
        guard scanner.directoryExists(at: cargoPath) else { return [] }

        let cacheDirs = [
            ("\(cargoPath)/registry/cache", "Cargo registry 缓存"),
            ("\(cargoPath)/registry/src", "Cargo registry 源码"),
            ("\(cargoPath)/git/db", "Cargo git 依赖"),
        ]

        for (path, name) in cacheDirs {
            guard scanner.directoryExists(at: path) else { continue }
            let size = try await context.directoryMeasurement(at: path).allocatedBytes
            guard size > 0 else { continue }
            items.append(CleanableItem(
                path: path, displayName: name, size: size,
                category: .developerCaches, subcategory: "cargo",
                evidenceTags: ["cache", "developer-tool", "cargo"]
            ))
        }

        return items
    }

    // MARK: - Go

    private func scanGo(context: ScanContext) async throws -> [CleanableItem] {
        var items: [CleanableItem] = []

        // 模块缓存整目录一条：下载缓存（cache/）与解压后的模块都在其中
        let path = await goModuleCache.resolvedPath()
        if scanner.directoryExists(at: path) {
            let size = try await context.directoryMeasurement(at: path).allocatedBytes
            if size > 0 {
                items.append(CleanableItem(
                    path: path, displayName: "Go 模块缓存", size: size,
                    category: .developerCaches, subcategory: "go",
                    evidenceTags: ["cache", "developer-tool", "go", GoModuleCache.evidenceTag]
                ))
            }
        }

        // Go build cache
        let goCachePath = "\(home)/Library/Caches/go-build"
        if scanner.directoryExists(at: goCachePath) {
            let size = try await context.directoryMeasurement(at: goCachePath).allocatedBytes
            if size > 0 {
                items.append(CleanableItem(
                    path: goCachePath, displayName: "Go 构建缓存", size: size,
                    category: .developerCaches, subcategory: "go",
                    evidenceTags: ["cache", "developer-tool", "go"]
                ))
            }
        }

        return items
    }

    // MARK: - pip (Python)

    private func scanPip(context: ScanContext) async throws -> [CleanableItem] {
        var items: [CleanableItem] = []

        let pipPaths = [
            ("\(home)/.cache/pip", "pip 下载缓存"),
            ("\(home)/Library/Caches/pip", "pip 下载缓存 (macOS)"),
        ]

        for (path, name) in pipPaths {
            guard scanner.directoryExists(at: path) else { continue }
            let size = try await context.directoryMeasurement(at: path).allocatedBytes
            guard size > 0 else { continue }
            items.append(CleanableItem(
                path: path, displayName: name, size: size,
                category: .developerCaches, subcategory: "pip",
                evidenceTags: ["cache", "developer-tool", "pip"]
            ))
        }

        return items
    }

    // MARK: - SwiftPM

    private func scanSwiftPM(context: ScanContext) async throws -> [CleanableItem] {
        var items: [CleanableItem] = []

        let spmPaths = [
            ("\(home)/Library/Caches/org.swift.swiftpm", "SwiftPM 缓存"),
            ("\(home)/Library/org.swift.swiftpm", "SwiftPM 数据"),
        ]

        for (path, name) in spmPaths {
            guard scanner.directoryExists(at: path) else { continue }
            let size = try await context.directoryMeasurement(at: path).allocatedBytes
            guard size > 0 else { continue }
            items.append(CleanableItem(
                path: path, displayName: name, size: size,
                category: .developerCaches, subcategory: "swiftpm",
                evidenceTags: ["cache", "developer-tool", "swiftpm"]
            ))
        }

        return items
    }
}
