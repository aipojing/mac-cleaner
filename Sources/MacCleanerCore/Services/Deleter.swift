import Foundation
import Darwin

public struct Deleter: Sendable {
    private let policyCatalog: any DeletionPolicyProviding
    private let identityProvider: any FileIdentityProviding
    private let executor: any SecureDeletionExecuting

    public init(
        policyCatalog: any DeletionPolicyProviding = DeletionPolicyCatalog(),
        identityProvider: any FileIdentityProviding = POSIXFileIdentityProvider(),
        executor: any SecureDeletionExecuting = SecureDeletionExecutor()
    ) {
        self.policyCatalog = policyCatalog
        self.identityProvider = identityProvider
        self.executor = executor
    }

    public func delete(
        items: [CleanableItem],
        module: ModuleIdentifier,
        dryRun: Bool = false,
        useTrash: Bool = true,
        onProgress: (@Sendable (String, Int, Int) -> Void)? = nil
    ) -> CleanupReport {
        var deleted: [CleanedItem] = []
        var failed: [FailedItem] = []
        let total = items.count

        // 按模块取删除策略，构造执行层 guard。AI 层没有 policy 写入口。
        let policy = policyCatalog.policy(for: module)
        let guardrail = DeletionGuard(
            allowedRoots: policy.allowedRoots,
            identityProvider: identityProvider,
            protectedExactPaths: policy.protectedExactPaths,
            protectedSubtrees: policy.protectedSubtrees
        )

        for (index, item) in items.enumerated() {
            if CleanupInterrupt.shared.isInterrupted {
                failed.append(FailedItem(
                    path: item.path,
                    error: "清理已中断，此项未开始",
                    reason: .unknown,
                    expectedSize: item.size
                ))
                continue
            }
            if let onProgress {
                onProgress(item.displayName, index + 1, total)
            } else {
                CleanupItemProgress.report(item.displayName, completed: index + 1, total: total)
            }

            let target: DeletionGuard.ValidatedTarget
            switch validate(item, with: guardrail, delegatedSubtrees: policy.delegatedSubtrees) {
            case .failure(let failure):
                failed.append(failure)
                continue
            case .success(let validatedTarget):
                target = validatedTarget
            }

            if let failure = missingContentFingerprintFailure(item, enforced: policy.rejectOnContentDrift) {
                failed.append(failure)
                continue
            }

            if dryRun {
                if policy.rejectOnContentDrift,
                   contentDrifted(item, at: target.canonicalPath) {
                    failed.append(FailedItem(
                        path: item.path,
                        error: "文件内容在扫描后已变化（修改时间或大小不一致）",
                        reason: .contentModified,
                        expectedSize: item.size
                    ))
                    continue
                }
                deleted.append(.previewed(path: item.path, expectedSize: item.size))
                continue
            }

            let fingerprint: DeletionContentFingerprint?
            if policy.rejectOnContentDrift,
               let modificationNanoseconds = item.recordedModificationNanoseconds,
               let logicalSize = item.recordedContentSize {
                fingerprint = DeletionContentFingerprint(
                    modificationNanoseconds: modificationNanoseconds,
                    logicalSize: logicalSize
                )
            } else {
                fingerprint = nil
            }
            switch executor.execute(
                target: target,
                expectedSize: item.size,
                expectedFingerprint: fingerprint,
                mode: useTrash ? .trash : .permanent
            ) {
            case .cleaned(let cleanedItem):
                deleted.append(cleanedItem)
            case .failed(let failedItem):
                failed.append(failedItem)
            }
        }

        return CleanupReport(
            module: module,
            deletedItems: deleted,
            failedItems: failed,
            dryRun: dryRun
        )
    }

    /// 单条目验证结果：成功给出用于 fd-relative 执行的绑定目标。
    private enum ValidationOutcome {
        case success(DeletionGuard.ValidatedTarget)
        case failure(FailedItem)
    }

    private func validate(
        _ item: CleanableItem,
        with guardrail: DeletionGuard,
        delegatedSubtrees: [LargeFileProtectedZone]
    ) -> ValidationOutcome {
        let target: DeletionGuard.ValidatedTarget
        do {
            target = try guardrail.validatedTarget(path: item.path, expectedIdentity: item.fileIdentity)
        } catch let guardError as DeletionGuardError {
            let zone = guardError == .protectedSubtree
                ? delegatedZone(containing: item.path, in: delegatedSubtrees)
                : nil
            return .failure(FailedItem(
                path: item.path,
                error: zone?.rejectionMessage ?? Self.describe(guardError),
                reason: Self.reason(for: guardError),
                expectedSize: item.size
            ))
        } catch {
            return .failure(FailedItem(
                path: item.path,
                error: "无法确认文件身份",
                reason: .identityUnavailable,
                expectedSize: item.size
            ))
        }

        return .success(target)
    }

    /// 被受保护子树拒绝的目标若属于转交给专门模块的子树，返回该子树，
    /// 用于让失败信息指向对应模块。与 guard 一样在解析后的路径空间比较。
    private func delegatedZone(
        containing path: String,
        in zones: [LargeFileProtectedZone]
    ) -> LargeFileProtectedZone? {
        guard !zones.isEmpty else { return nil }
        let candidates = [path, canonicalized(path)]
        return zones.first { zone in
            let roots = [zone.path, identityProvider.resolvedPath(zone.path)]
            return roots.contains { root in
                candidates.contains { LargeFileProtection.isInside(root: root, path: $0) }
            }
        }
    }

    /// 父目录解析符号链接后的路径（与 guard 的比较空间一致）；失败时原样返回。
    private func canonicalized(_ path: String) -> String {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        guard let parent = try? identityProvider.canonicalParent(of: standardized) else { return standardized }
        return (parent as NSString).appendingPathComponent((standardized as NSString).lastPathComponent)
    }

    /// 要求内容指纹的模块在指纹缺失时拒绝删除，避免跳过漂移检查。
    private func missingContentFingerprintFailure(
        _ item: CleanableItem,
        enforced: Bool
    ) -> FailedItem? {
        guard enforced else { return nil }
        guard item.recordedModificationNanoseconds == nil || item.recordedContentSize == nil else {
            return nil
        }
        return FailedItem(
            path: item.path,
            error: "扫描后无法确认文件未变化",
            reason: .contentModified,
            expectedSize: item.size
        )
    }

    /// 对验证过的规范化路径重新 lstat，比对扫描时记录的 mtime（纳秒）与 size。
    /// 调用方已拒绝缺少完整指纹的条目。lstat 失败按漂移处理（拒绝删除）。
    private func contentDrifted(_ item: CleanableItem, at canonicalPath: String) -> Bool {
        guard let expectedMtime = item.recordedModificationNanoseconds,
              let expectedSize = item.recordedContentSize
        else { return false }

        var st = stat()
        guard lstat(canonicalPath, &st) == 0 else { return true }

        let currentMtime = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000
            + Int64(st.st_mtimespec.tv_nsec)
        return currentMtime != expectedMtime || Int64(st.st_size) != expectedSize
    }

    /// 将 guard 拒绝原因映射到报告失败原因。
    private static func reason(for error: DeletionGuardError) -> FailureReason {
        switch error {
        case .targetMissing:
            return .notFound
        case .invalidFinalComponent, .outsideAllowedRoots, .protectedRoot, .protectedSubtree, .symbolicLink:
            return .unsafeTarget
        case .identityChanged:
            return .identityChanged
        case .identityUnavailable:
            return .identityUnavailable
        }
    }

    private static func describe(_ error: DeletionGuardError) -> String {
        switch error {
        case .invalidFinalComponent:
            return "目标路径的最终组件不安全"
        case .targetMissing:
            return "目标不存在或无法访问"
        case .outsideAllowedRoots:
            return "目标超出本模块允许的清理范围"
        case .protectedRoot:
            return "目标是受保护的系统或用户路径"
        case .protectedSubtree:
            return "目标位于受保护的系统目录内"
        case .symbolicLink:
            return "目标是符号链接，已拒绝执行"
        case .identityChanged:
            return "文件在扫描后已被替换或移动"
        case .identityUnavailable:
            return "无法确认文件身份"
        }
    }

}
