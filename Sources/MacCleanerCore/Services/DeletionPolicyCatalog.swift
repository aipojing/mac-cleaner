import Foundation

/// 单个模块的删除策略：允许根目录 + 受保护路径集合。
public struct DeletionPolicy: Sendable {
    public let allowedRoots: [String]
    public let protectedExactPaths: [String]
    public let protectedSubtrees: [String]
    /// 删除前是否强制校验内容未漂移（mtime + size 与扫描快照一致）。
    /// 只对"删错版本代价高"的模块（large-files）开启；缓存类模块内容
    /// 合法变化频繁，开启只会推高失败率，因此默认关闭。
    public let rejectOnContentDrift: Bool
    /// 归其他专门模块管理的子树。路径已包含在 `protectedSubtrees` 中；
    /// 这里额外记录归属，用于让失败信息指向对应模块。
    public let delegatedSubtrees: [LargeFileProtectedZone]

    public init(
        allowedRoots: [String],
        protectedExactPaths: [String],
        protectedSubtrees: [String],
        rejectOnContentDrift: Bool = false,
        delegatedSubtrees: [LargeFileProtectedZone] = []
    ) {
        self.allowedRoots = allowedRoots
        self.protectedExactPaths = protectedExactPaths
        self.protectedSubtrees = protectedSubtrees
        self.rejectOnContentDrift = rejectOnContentDrift
        self.delegatedSubtrees = delegatedSubtrees
    }
}

public protocol DeletionPolicyProviding: Sendable {
    func policy(for module: ModuleIdentifier) -> DeletionPolicy
}

/// 生产策略目录。允许根目录从注入的 home / developer directory 生成，
/// 不读取任何 AI 输出。所有模块共享同一套受保护路径基线。
public struct DeletionPolicyCatalog: DeletionPolicyProviding {
    /// 所有模块共用的系统目录。磁盘可视化的删除策略也使用这份清单。
    public static let baselineProtectedSubtrees = [
        "/System",
        "/usr/bin",
        "/usr/lib",
        "/usr/sbin",
        "/usr/share",
        "/bin",
        "/sbin",
        "/private/var/db",
    ]

    private let home: String
    private let protectedExactPaths: [String]
    private let protectedSubtrees: [String]
    private let projectRoots: [String]
    private let androidEnvironment: [String: String]

    /// - Parameters:
    ///   - projectRoots: 项目构建产物模块当前生效的扫描根；
    ///     nil 时为 `[home]`（与未配置扫描根时的默认值一致）。
    ///   - androidEnvironment: Android SDK 根目录候选使用的环境变量
    ///     （与 `AndroidSDKModule` 注入的环境一致）。
    public init(
        home: String = DiskScanner.homeDirectory,
        projectRoots: [String]? = nil,
        androidEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.home = home
        self.projectRoots = projectRoots ?? [home]
        self.androidEnvironment = androidEnvironment
        self.protectedExactPaths = ["/", home]
        self.protectedSubtrees = Self.baselineProtectedSubtrees
    }

    public func policy(for module: ModuleIdentifier) -> DeletionPolicy {
        // 大文件模块：容器虚拟机数据与模型缓存只展示，删除转交专门模块。
        let delegated = module == .largeFiles ? LargeFileProtection.zones(home: home) : []
        // AI 工具数据的容器目录（如 ~/.codex/ops）本身不可删除，只能删其下的条目
        let containers = module == .aiToolCaches ? AIToolDataLayout(home: home).containers : []
        return DeletionPolicy(
            allowedRoots: allowedRoots(for: module),
            protectedExactPaths: protectedExactPaths + containers,
            protectedSubtrees: protectedSubtrees + delegated.map(\.path),
            // 大文件删除不可恢复且用户按内容挑选，扫描后内容漂移必须拒删；
            // 其他模块（缓存/日志等）内容合法变化频繁，不强制。
            rejectOnContentDrift: module == .largeFiles,
            delegatedSubtrees: delegated
        )
    }

    private func allowedRoots(for module: ModuleIdentifier) -> [String] {
        switch module {
        case .developerCaches:
            return [
                "\(home)/.gradle/caches",
                "\(home)/.gradle/daemon",
                "\(home)/.gradle/wrapper/dists",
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
                "/usr/local/Cellar",
                "/opt/homebrew/Cellar",
                "\(home)/.cargo/registry/cache",
                "\(home)/.cargo/registry/src",
                "\(home)/.cargo/git/db",
                "\(home)/go/pkg/mod/cache",
                "\(home)/go/pkg/mod",
                "\(home)/.cache/pip",
                "\(home)/Library/Caches/pip",
                "\(home)/.cache/uv",
                "\(home)/Library/Caches/go-build",
                "\(home)/Library/Caches/org.swift.swiftpm",
                "\(home)/Library/org.swift.swiftpm",
            ]
        case .iosSimulators:
            return [
                "\(home)/Library/Developer/CoreSimulator/Devices",
                "\(home)/Library/Developer/CoreSimulator/Profiles/Runtimes",
            ]
        case .xcode:
            return [
                "\(home)/Library/Developer/Xcode/DerivedData",
                "\(home)/Library/Developer/Xcode/Archives",
                "\(home)/Library/Developer/Xcode/iOS DeviceSupport",
                "\(home)/Library/Developer/Xcode/watchOS DeviceSupport",
                "\(home)/Library/Developer/CoreSimulator/Caches",
            ]
        case .aiToolCaches:
            return AIToolCachesModule.homeRoots(home: home)
        case .applicationCaches:
            return ["\(home)/Library/Caches"]
        case .docker:
            return [
                "\(home)/Library/Containers/com.docker.docker/Data",
                "\(home)/.docker/buildx",
                // DockerModule 同时产出这两个应用缓存候选，策略表必须与扫描范围对齐
                "\(home)/Library/Caches/com.docker.docker",
                "\(home)/Library/Caches/Docker",
            ]
        case .systemLogs:
            return [
                "\(home)/Library/Logs",
                "\(home)/Library/Logs/DiagnosticReports",
            ]
        case .androidSDK:
            // 允许根：模块明确识别的 SDK 子目录候选（含环境变量指定的 SDK 根）
            // 与 AVD、Gradle 缓存。
            var roots: [String] = [
                "\(home)/.gradle/caches",
                "\(home)/.android/avd",
                "\(home)/.android/cache",
            ]
            for sdkRoot in AndroidSDKModule.sdkRootCandidates(home: home, environment: androidEnvironment) {
                for sub in ["platforms", "build-tools", "ndk", "cmake", "system-images"] {
                    roots.append("\(sdkRoot)/\(sub)")
                }
            }
            return roots
        case .projectArtifacts:
            // 允许根等于当前生效的扫描根列表（命令行 --project-root 同样生效）
            return projectRoots
        case .largeFiles, .duplicateFiles:
            return [home]
        }
    }
}
