import Foundation

/// 容器运行时虚拟条目的编码与构造。
///
/// 这些条目没有文件身份（与模拟器条目相同），路径形如
/// `docker-context:<上下文>/<动作>`。这种写法是 `standardizingPath` 的不动点
/// （`CandidateMerger` 会规范化路径，`scheme://` 里的双斜杠会被合并）。
/// 悬空镜像挂在全部未使用镜像之下（`.../unused-images/dangling-images`，
/// 带 `sub-artifact` 标签），
/// 统计与清理共用 `CandidateCoverage`：两者同选时只执行 `image prune -a`，
/// 模块合计也不重复计数。
public enum ContainerRuntimeItem {
    public static let scheme = "docker-context:"
    public static let subcategoryPrefix = "container-runtime:"
    /// 只作说明、不可选择的条目（数据卷、未启动的运行时、Docker Desktop 虚拟磁盘）。
    public static let informationalTag = "informational"
    public static let runtimeStoppedTag = "runtime-stopped"
    public static let volumesTag = "docker-volumes"
    /// Colima 条目携带 profile（来自上下文端点），清理后据此定位虚拟机磁盘。
    public static let colimaProfileTagPrefix = "colima-profile="
    /// 扫描时记录的 docker 端点。清理前再次校验，非 `unix://` 直接拒绝。
    public static let endpointTagPrefix = "docker-endpoint="

    /// 条目所属的 Colima profile；非 Colima 条目返回 nil。
    public static func endpoint(of item: CleanableItem) -> String? {
        item.evidenceTags
            .first { $0.hasPrefix(endpointTagPrefix) }
            .map { String($0.dropFirst(endpointTagPrefix.count)) }
    }

    public static func hasLocalUnixEndpoint(_ item: CleanableItem) -> Bool {
        guard let endpoint = endpoint(of: item) else { return false }
        return endpoint.lowercased().hasPrefix("unix://")
    }

    public static func colimaProfile(of item: CleanableItem) -> String? {
        item.evidenceTags
            .first { $0.hasPrefix(colimaProfileTagPrefix) }
            .map { String($0.dropFirst(colimaProfileTagPrefix.count)) }
            .flatMap { DockerOutputParser.isValidContextName($0) ? $0 : nil }
    }

    public struct Reference: Sendable, Equatable {
        public let context: String
        public let action: ContainerPruneAction
    }

    /// 可执行条目的上下文与动作；说明条目或非本模块条目返回 nil。
    public static func reference(of item: CleanableItem) -> Reference? {
        guard item.category == .docker,
              !item.evidenceTags.contains(informationalTag),
              let subcategory = item.subcategory,
              subcategory.hasPrefix(subcategoryPrefix),
              let action = ContainerPruneAction(rawValue: String(subcategory.dropFirst(subcategoryPrefix.count))),
              let context = context(ofPath: item.path),
              item.path == path(context: context, action: action)
        else { return nil }
        return Reference(context: context, action: action)
    }

    public static func contextPath(_ context: String) -> String {
        scheme + context
    }

    public static func path(context: String, action: ContainerPruneAction) -> String {
        switch action {
        case .danglingImages:
            return "\(scheme)\(context)/\(ContainerPruneAction.unusedImages.rawValue)/\(action.rawValue)"
        default:
            return "\(scheme)\(context)/\(action.rawValue)"
        }
    }

    // MARK: - 构造

    static func actionItem(
        context: DockerContextInfo,
        action: ContainerPruneAction,
        size: Int64
    ) -> CleanableItem {
        var tags = baseTags(context) + [action.rawValue]
        if action == .danglingImages { tags.append(CandidateCoverage.subArtifactTag) }
        return CleanableItem(
            path: path(context: context.name, action: action),
            displayName: "\(context.name)：\(action.displayName)\(sizeNote(for: action))",
            size: size,
            category: .docker,
            subcategory: subcategoryPrefix + action.rawValue,
            evidenceTags: tags
        )
    }

    static func volumesItem(context: DockerContextInfo, usage: DockerDiskUsage) -> CleanableItem {
        CleanableItem(
            path: contextPath(context.name) + "/volumes",
            displayName: "\(context.name)：数据卷占用 \(usage.volumesSizeText)（含用户数据，仅展示，不提供删除）",
            size: 0,
            category: .docker,
            subcategory: subcategoryPrefix + "volumes",
            evidenceTags: baseTags(context) + [volumesTag, informationalTag]
        )
    }

    static func remoteItem(context: DockerContextInfo) -> CleanableItem {
        CleanableItem(
            path: contextPath(context.name) + "/remote",
            displayName: "\(context.name)：远程上下文，不在此清理",
            size: 0,
            category: .docker,
            subcategory: subcategoryPrefix + "remote",
            evidenceTags: baseTags(context) + [informationalTag]
        )
    }

    static func stoppedItem(context: DockerContextInfo) -> CleanableItem {
        CleanableItem(
            path: contextPath(context.name) + "/runtime",
            displayName: "\(context.name)：\(context.runtime.displayName) 未运行，无法统计（不会自动启动）",
            size: 0,
            category: .docker,
            subcategory: subcategoryPrefix + "stopped",
            evidenceTags: baseTags(context) + [runtimeStoppedTag, informationalTag]
        )
    }

    /// 构建缓存的显示值取 `system df` 的全部可回收量，而 `builder prune -f`
    /// （不带 `-a`）只清理悬空缓存，实际释放可能更少。
    static let buildCacheSizeNote = "（实际释放以 docker 输出为准，可能小于显示值）"

    private static func sizeNote(for action: ContainerPruneAction) -> String {
        action == .buildCache ? buildCacheSizeNote : ""
    }

    private static func baseTags(_ context: DockerContextInfo) -> [String] {
        let profile = context.colimaProfile.map { [colimaProfileTagPrefix + $0] } ?? []
        return ["container", "docker", context.runtime.rawValue, endpointTagPrefix + context.endpoint] + profile
    }

    private static func context(ofPath path: String) -> String? {
        guard path.hasPrefix(scheme) else { return nil }
        let rest = path.dropFirst(scheme.count)
        guard let name = rest.split(separator: "/").first.map(String.init),
              DockerOutputParser.isValidContextName(name)
        else { return nil }
        return name
    }
}
