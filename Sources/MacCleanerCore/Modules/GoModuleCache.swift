import Foundation

/// Go 模块缓存（GOMODCACHE）的路径来源与清理方式。
///
/// - 路径：`go` 可执行时取 `go env GOMODCACHE`，否则取 `~/go/pkg/mod`。
/// - 清理：`go` 可执行时调用 `go clean -modcache`；否则先递归补上属主写权限
///   （解压后的模块目录是只读的），再交给 `Deleter`。
struct GoModuleCache: Sendable {
    static let evidenceTag = "go-module-cache"

    let home: String
    let shell: any ShellExecutor
    let identityProvider: any FileIdentityProviding

    var defaultPath: String { "\(home)/go/pkg/mod" }

    /// `go env GOMODCACHE` 的结果；`go` 不可执行或输出不是绝对路径时为 nil。
    func reportedPath() async -> String? {
        guard let output = try? await shell.run("go", arguments: ["env", "GOMODCACHE"]),
              output.isSuccess
        else { return nil }
        let path = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.hasPrefix("/") ? path : nil
    }

    /// 扫描使用的路径。
    func resolvedPath() async -> String {
        await reportedPath() ?? defaultPath
    }

    /// 模块缓存位置的安全校验。`go clean -modcache` 会删除 GOMODCACHE 指向的整个目录，
    /// 而且不经过 `DeletionGuard`，所以扫描与清理前都要确认它确实是一个 Go 模块缓存：
    /// - 不能是 `/`、主目录本身或主目录的祖先；
    /// - 不能是主目录第一层的非隐藏目录本身（`~/Documents`、`~/Desktop` 等）；
    /// - 不能落在 `DeletionPolicyCatalog` 的受保护路径或受保护子树内；
    /// - 目录内必须有 `cache/download`（Go 模块缓存的结构特征）。
    ///
    /// 返回 nil 表示通过；否则返回拒绝原因。比较在 realpath 空间进行。
    func unsafeReason(for path: String) -> String? {
        let resolved = identityProvider.resolvedPath(path)
        let resolvedHome = identityProvider.resolvedPath(home)
        if resolved == "/" || resolved == resolvedHome || resolvedHome.hasPrefix(resolved + "/") {
            return "GOMODCACHE 指向根目录、主目录或其上级目录"
        }
        let parent = (resolved as NSString).deletingLastPathComponent
        if parent == resolvedHome, !(resolved as NSString).lastPathComponent.hasPrefix(".") {
            return "GOMODCACHE 指向主目录下的普通目录"
        }
        let policy = DeletionPolicyCatalog(home: home).policy(for: .developerCaches)
        let protectedExact = policy.protectedExactPaths.map(identityProvider.resolvedPath)
        let protectedSubtrees = policy.protectedSubtrees.map(identityProvider.resolvedPath)
        if protectedExact.contains(resolved)
            || protectedSubtrees.contains(where: { resolved == $0 || resolved.hasPrefix($0 + "/") }) {
            return "GOMODCACHE 位于受保护的系统路径"
        }
        var isDirectory: ObjCBool = false
        let download = (resolved as NSString).appendingPathComponent("cache/download")
        guard FileManager.default.fileExists(atPath: download, isDirectory: &isDirectory), isDirectory.boolValue else {
            return "GOMODCACHE 下没有 cache/download，不像 Go 模块缓存"
        }
        return nil
    }

    func clean(_ item: CleanableItem, dryRun: Bool) async -> CleanupReport {
        if let reason = unsafeReason(for: item.path) {
            return report(failed: unsafeFailure(item, reason: reason), dryRun: dryRun)
        }
        if let reported = await reportedPath() {
            return await cleanWithGo(item, reportedPath: reported, dryRun: dryRun)
        }
        return cleanWithoutGo(item, dryRun: dryRun)
    }

    private func unsafeFailure(_ item: CleanableItem, reason: String) -> FailedItem {
        FailedItem(
            path: item.path,
            error: "\(reason)，已拒绝清理",
            reason: .unsafeTarget,
            expectedSize: item.size
        )
    }

    private func cleanWithGo(_ item: CleanableItem, reportedPath: String, dryRun: Bool) async -> CleanupReport {
        // go clean 删除的是“当前”的 GOMODCACHE；与扫描时的条目不一致时拒绝执行。
        guard identityProvider.resolvedPath(reportedPath) == identityProvider.resolvedPath(item.path) else {
            return report(failed: FailedItem(
                path: item.path,
                error: "GOMODCACHE 已变为 \(reportedPath)，与扫描结果不一致，已拒绝执行",
                reason: .unsafeTarget,
                expectedSize: item.size
            ), dryRun: dryRun)
        }
        // 删除的是 go 当前报告的位置：它本身也必须通过安全校验
        if let reason = unsafeReason(for: reportedPath) {
            return report(failed: unsafeFailure(item, reason: reason), dryRun: dryRun)
        }
        if dryRun {
            return report(deleted: .previewed(path: item.path, expectedSize: item.size), dryRun: true)
        }
        let output: ShellOutput
        do {
            output = try await shell.run("go", arguments: ["clean", "-modcache"])
        } catch {
            return report(failed: commandFailure(item, message: error.localizedDescription), dryRun: false)
        }
        guard output.isSuccess else {
            let message = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return report(failed: commandFailure(item, message: message), dryRun: false)
        }
        let removed = !identityProvider.exists(at: item.path)
        return report(
            deleted: .permanentlyRemoved(path: item.path, expectedSize: item.size, verified: removed),
            dryRun: false
        )
    }

    private func cleanWithoutGo(_ item: CleanableItem, dryRun: Bool) -> CleanupReport {
        let catalog = DeletionPolicyCatalog(home: home)
        if !dryRun {
            let policy = catalog.policy(for: .developerCaches)
            let guardrail = DeletionGuard(
                allowedRoots: policy.allowedRoots,
                identityProvider: identityProvider,
                protectedExactPaths: policy.protectedExactPaths,
                protectedSubtrees: policy.protectedSubtrees
            )
            // 只对通过删除策略校验的目标改权限；未通过的交给 Deleter 记录失败原因。
            if let target = try? guardrail.validatedTarget(path: item.path, expectedIdentity: item.fileIdentity) {
                OwnerWritePermission.grant(under: target.canonicalPath)
            }
        }
        return Deleter(policyCatalog: catalog, identityProvider: identityProvider)
            .delete(items: [item], module: .developerCaches, dryRun: dryRun, useTrash: false)
    }

    private func commandFailure(_ item: CleanableItem, message: String) -> FailedItem {
        FailedItem(
            path: item.path,
            error: "go clean -modcache 失败：\(message.isEmpty ? "未知错误" : message)",
            reason: .unknown,
            expectedSize: item.size
        )
    }

    private func report(deleted: CleanedItem? = nil, failed: FailedItem? = nil, dryRun: Bool) -> CleanupReport {
        CleanupReport(
            module: .developerCaches,
            deletedItems: deleted.map { [$0] } ?? [],
            failedItems: failed.map { [$0] } ?? [],
            dryRun: dryRun
        )
    }
}
