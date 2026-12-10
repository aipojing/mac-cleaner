import Foundation

/// 容器运行时类型，按 docker 上下文的端点识别。
public enum ContainerRuntimeKind: String, Sendable, Equatable {
    case dockerDesktop = "docker-desktop"
    case colima
    case orbStack = "orbstack"
    case other = "docker-engine"

    public var displayName: String {
        switch self {
        case .dockerDesktop: return "Docker Desktop"
        case .colima: return "Colima"
        case .orbStack: return "OrbStack"
        case .other: return "Docker"
        }
    }
}

/// `docker context ls` 的一项。名称已通过 `DockerOutputParser.isValidContextName` 校验。
public struct DockerContextInfo: Sendable, Equatable {
    public let name: String
    public let endpoint: String

    public init(name: String, endpoint: String) {
        self.name = name
        self.endpoint = endpoint
    }

    /// 只有本机 unix socket 可以清理。空端点、`ssh://` 与 `tcp://` 都不是。
    public var isLocalUnixEndpoint: Bool {
        endpoint.lowercased().hasPrefix("unix://")
    }

    public var runtime: ContainerRuntimeKind {
        if colimaProfile != nil { return .colima }
        if endpoint.contains("/.orbstack/") { return .orbStack }
        if endpoint.contains("/.docker/run/docker.sock")
            || endpoint.contains("/Library/Containers/com.docker.docker/") {
            return .dockerDesktop
        }
        return .other
    }

    /// Colima profile：端点形如 `unix://<home>/.colima/<profile>/docker.sock`。
    public var colimaProfile: String? {
        let components = endpoint.split(separator: "/").map(String.init)
        guard let index = components.lastIndex(of: ".colima"),
              index + 2 == components.count - 1,
              components.last == "docker.sock"
        else { return nil }
        let profile = components[index + 1]
        return DockerOutputParser.isValidContextName(profile) ? profile : nil
    }

    /// Colima 在 Lima 里的实例名：`default` profile 为 `colima`，其余为 `colima-<profile>`。
    public var colimaInstanceName: String? {
        guard let profile = colimaProfile else { return nil }
        return profile == "default" ? "colima" : "colima-\(profile)"
    }
}

/// `docker system df` 的汇总（字节，docker 以十进制单位报告）。
public struct DockerDiskUsage: Sendable, Equatable {
    public let imagesReclaimable: Int64
    public let containersReclaimable: Int64
    public let buildCacheReclaimable: Int64
    public let volumesSize: Int64
    /// docker 原样输出的数据卷占用文字（例如 `11.27GB`），仅用于说明。
    public let volumesSizeText: String

    public init(
        imagesReclaimable: Int64,
        containersReclaimable: Int64,
        buildCacheReclaimable: Int64,
        volumesSize: Int64,
        volumesSizeText: String
    ) {
        self.imagesReclaimable = imagesReclaimable
        self.containersReclaimable = containersReclaimable
        self.buildCacheReclaimable = buildCacheReclaimable
        self.volumesSize = volumesSize
        self.volumesSizeText = volumesSizeText
    }
}

/// 容器运行时条目可执行的清理动作。这里是 docker 清理参数的唯一来源，
/// 任何动作都不涉及数据卷（不得出现 `--volumes`、`volume prune/rm`）。
public enum ContainerPruneAction: String, CaseIterable, Sendable {
    case buildCache = "build-cache"
    case danglingImages = "dangling-images"
    case unusedImages = "unused-images"
    case stoppedContainers = "stopped-containers"

    public var dockerArguments: [String] {
        switch self {
        case .buildCache: return ["builder", "prune", "-f"]
        case .danglingImages: return ["image", "prune", "-f"]
        case .unusedImages: return ["image", "prune", "-a", "-f"]
        case .stoppedContainers: return ["container", "prune", "-f"]
        }
    }

    public var displayName: String {
        switch self {
        case .buildCache: return "构建缓存"
        case .danglingImages: return "悬空镜像"
        case .unusedImages: return "全部未使用镜像"
        case .stoppedContainers: return "已停止的容器"
        }
    }

    /// 全部未使用镜像与已停止的容器删除后可能需要重新拉取或丢失容器内改动，
    /// 只能在图形界面逐项确认。
    public var isBulkEligible: Bool {
        switch self {
        case .buildCache, .danglingImages: return true
        case .unusedImages, .stoppedContainers: return false
        }
    }
}

/// Colima 上下文清理前后虚拟机磁盘文件的宿主机占用（字节）。
public struct ContainerHostDiskChange: Sendable, Equatable {
    public let context: String
    public let before: Int64
    public let afterPrune: Int64
    /// 执行 fstrim 之后的占用；未执行 fstrim 或无法测量时为 nil。
    public let afterTrim: Int64?

    public init(context: String, before: Int64, afterPrune: Int64, afterTrim: Int64?) {
        self.context = context
        self.before = before
        self.afterPrune = afterPrune
        self.afterTrim = afterTrim
    }
}
