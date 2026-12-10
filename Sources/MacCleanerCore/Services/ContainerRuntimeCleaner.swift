import Darwin
import Foundation

/// 执行容器运行时条目的清理：对每个上下文运行对应的 docker prune 命令。
///
/// - 命令只来自 `ContainerPruneAction.dockerArguments`，从不涉及数据卷；
/// - 说明条目（数据卷、未运行的运行时）一律拒绝；
/// - 被同选父条目覆盖的子条目（悬空镜像 ⊂ 全部未使用镜像）不重复执行；
/// - Colima 上下文：清理前后测量虚拟机磁盘文件的宿主机占用，没有下降时
///   在该 profile 内执行一次 `fstrim -a`，结果写入说明。
public struct ContainerRuntimeCleaner: Sendable {
    public struct Outcome: Sendable {
        public var deleted: [CleanedItem] = []
        public var failed: [FailedItem] = []
        public var notes: [String] = []
        public var hostDiskChanges: [ContainerHostDiskChange] = []
    }

    private let shell: any ShellExecutor
    private let docker: String?
    private let colima: String?
    private let home: String
    private let measureAllocatedBytes: @Sendable (String) -> Int64?

    public init(
        shell: any ShellExecutor,
        docker: String?,
        colima: String?,
        home: String,
        measureAllocatedBytes: @escaping @Sendable (String) -> Int64? = ContainerRuntimeCleaner.allocatedBytes
    ) {
        self.shell = shell
        self.docker = docker
        self.colima = colima
        self.home = home
        self.measureAllocatedBytes = measureAllocatedBytes
    }

    public func clean(items: [CleanableItem], dryRun: Bool) async -> Outcome {
        var outcome = Outcome()
        var runnable: [(item: CleanableItem, reference: ContainerRuntimeItem.Reference)] = []
        for item in CandidateCoverage.removingCovered(items) {
            if let reference = ContainerRuntimeItem.reference(of: item),
               ContainerRuntimeItem.hasLocalUnixEndpoint(item) {
                runnable.append((item, reference))
            } else {
                outcome.failed.append(FailedItem(
                    path: item.path,
                    error: rejectionMessage(for: item),
                    reason: .unsafeTarget,
                    expectedSize: item.size
                ))
            }
        }
        if dryRun {
            outcome.deleted += runnable.map { .previewed(path: $0.item.path, expectedSize: $0.item.size) }
            return outcome
        }
        guard let docker else {
            outcome.failed += runnable.map {
                FailedItem(path: $0.item.path, error: "未找到 docker 命令", reason: .unknown, expectedSize: $0.item.size)
            }
            return outcome
        }
        let grouped = Dictionary(grouping: runnable, by: \.reference.context)
        for context in grouped.keys.sorted() {
            let group = grouped[context] ?? []
            let partial = await clean(context: context, group: group, docker: docker)
            outcome.deleted += partial.deleted
            outcome.failed += partial.failed
            outcome.notes += partial.notes
            outcome.hostDiskChanges += partial.hostDiskChanges
        }
        return outcome
    }

    // MARK: - 单个上下文

    private func clean(
        context: String,
        group: [(item: CleanableItem, reference: ContainerRuntimeItem.Reference)],
        docker: String
    ) async -> Outcome {
        var outcome = Outcome()
        let colimaDisk = colimaProfile(for: group.map(\.item)).map { ($0, datadiskPath(profile: $0)) }
        let before = colimaDisk.flatMap { measureAllocatedBytes($0.1) }
        for (item, reference) in group {
            let arguments = ["--context", context] + reference.action.dockerArguments
            do {
                let output = try await shell.run(docker, arguments: arguments)
                if output.isSuccess {
                    outcome.deleted.append(.runtimePruned(
                        path: item.path,
                        expectedSize: item.size,
                        reclaimedBytes: DockerOutputParser.reclaimedBytes(from: output.stdout)
                    ))
                } else {
                    outcome.failed.append(failure(item, detail: ContainerRuntimeScanner.summary(of: output)))
                }
            } catch {
                outcome.failed.append(failure(item, detail: "\(error)"))
            }
        }
        if let (profile, disk) = colimaDisk, !outcome.deleted.isEmpty {
            await reclaimHostDisk(context: context, profile: profile, disk: disk, before: before, into: &outcome)
        }
        return outcome
    }

    private func rejectionMessage(for item: CleanableItem) -> String {
        if ContainerRuntimeItem.reference(of: item) != nil {
            return "远程上下文，不在此清理"
        }
        return "该条目仅供说明，不提供清理"
    }

    private func failure(_ item: CleanableItem, detail: String) -> FailedItem {
        FailedItem(path: item.path, error: "docker 清理失败：\(detail)", reason: .unknown, expectedSize: item.size)
    }

    // MARK: - Colima 宿主机磁盘

    private func colimaProfile(for items: [CleanableItem]) -> String? {
        items.lazy.compactMap(ContainerRuntimeItem.colimaProfile(of:)).first
    }

    private func datadiskPath(profile: String) -> String {
        let instance = profile == "default" ? "colima" : "colima-\(profile)"
        return "\(home)/.colima/_lima/_disks/\(instance)/datadisk"
    }

    private func reclaimHostDisk(
        context: String,
        profile: String,
        disk: String,
        before: Int64?,
        into outcome: inout Outcome
    ) async {
        guard let before, let afterPrune = measureAllocatedBytes(disk) else {
            outcome.notes.append("\(context)：无法读取 Colima 虚拟机磁盘 \(disk) 的宿主机占用，未检查空间是否归还")
            return
        }
        guard afterPrune >= before else {
            outcome.hostDiskChanges.append(.init(context: context, before: before, afterPrune: afterPrune, afterTrim: nil))
            outcome.notes.append("\(context)：Colima 虚拟机磁盘宿主机占用 \(Self.format(before)) → \(Self.format(afterPrune))")
            return
        }
        guard let colima else {
            outcome.hostDiskChanges.append(.init(context: context, before: before, afterPrune: afterPrune, afterTrim: nil))
            outcome.notes.append("\(context)：Colima 虚拟机磁盘宿主机占用未下降，且未找到 colima 命令，无法执行 fstrim")
            return
        }
        let trimNote = await runFstrim(colima: colima, profile: profile)
        let afterTrim = measureAllocatedBytes(disk)
        outcome.hostDiskChanges.append(.init(context: context, before: before, afterPrune: afterPrune, afterTrim: afterTrim))
        let afterText = afterTrim.map(Self.format) ?? "无法读取"
        outcome.notes.append(
            "\(context)：清理后 Colima 虚拟机磁盘宿主机占用未下降（\(Self.format(before))），"
                + "已执行 fstrim\(trimNote)，之后为 \(afterText)"
        )
    }

    /// 返回附加说明（成功时为空串）。
    private func runFstrim(colima: String, profile: String) async -> String {
        do {
            let output = try await shell.run(
                colima,
                arguments: ["ssh", "--profile", profile, "--", "sudo", "fstrim", "-a"]
            )
            return output.isSuccess ? "" : "（失败：\(ContainerRuntimeScanner.summary(of: output))）"
        } catch {
            return "（无法执行：\(error)）"
        }
    }

    private static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// 文件的实际分配大小（`st_blocks * 512`）；稀疏的虚拟机磁盘以此衡量宿主机占用。
    public static let allocatedBytes: @Sendable (String) -> Int64? = { path in
        var value = stat()
        guard lstat(path, &value) == 0 else { return nil }
        return Int64(value.st_blocks) * 512
    }
}
