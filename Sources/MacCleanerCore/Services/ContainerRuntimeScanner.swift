import Foundation

/// 通过 docker 命令统计各运行时的可回收量。只执行只读命令
/// （`context ls`、`system df`），从不启动运行时；所有命令经过 `ShellExecutor`。
struct ContainerRuntimeScanner: Sendable {
    struct Outcome: Sendable {
        var items: [CleanableItem] = []
        var issues: [ScanIssue] = []
    }

    /// 单次查询的结果：取得值，或产生一条 issue。
    private enum Lookup<Value: Sendable>: Sendable {
        case success(Value)
        case failure(ScanIssue)
    }

    /// 扫描类命令的执行器（调用方已套上时限，见 `init(shell:docker:commandTimeout:)`）。
    let shell: any ShellExecutor
    /// docker 可执行文件；nil 表示未找到。
    let docker: String?

    /// - Parameter commandTimeout: 每条只读 docker 命令的时限；超时记为
    ///   `timedOut` issue，只影响该命令所属的上下文。
    init(shell: any ShellExecutor, docker: String?, commandTimeout: Duration) {
        self.shell = TimeoutShellExecutor(base: shell, timeout: commandTimeout)
        self.docker = docker
    }

    func scan() async throws -> Outcome {
        guard let docker else {
            return Outcome(issues: [ScanIssue(
                path: "docker",
                reason: .commandUnavailable,
                message: "未找到 docker 命令，无法统计容器运行时的可回收空间"
            )])
        }
        let contexts: [DockerContextInfo]
        switch try await listContexts(docker: docker) {
        case let .success(found):
            contexts = found
        case let .failure(issue):
            return Outcome(issues: [issue])
        }

        var outcome = Outcome()
        for context in Self.uniqueByEndpoint(contexts) {
            try Task.checkCancellation()
            guard context.isLocalUnixEndpoint else {
                outcome.items.append(ContainerRuntimeItem.remoteItem(context: context))
                continue
            }
            let partial = try await scan(context: context, docker: docker)
            outcome.items += partial.items
            outcome.issues += partial.issues
        }
        return outcome
    }

    // MARK: - 上下文

    private func listContexts(docker: String) async throws -> Lookup<[DockerContextInfo]> {
        let issuePath = "docker"
        do {
            let output = try await shell.run(docker, arguments: ["context", "ls", "--format", "json"])
            guard output.isSuccess else {
                return .failure(ScanIssue(
                    path: issuePath,
                    reason: .commandUnavailable,
                    message: "docker context ls 失败：\(Self.summary(of: output))"
                ))
            }
            return .success(try DockerOutputParser.contexts(from: output.stdout))
        } catch is CancellationError {
            throw CancellationError()
        } catch let timeout as ShellCommandTimeoutError {
            return .failure(Self.timeoutIssue(path: issuePath, timeout))
        } catch {
            return .failure(ScanIssue(
                path: issuePath,
                reason: .commandUnavailable,
                message: "docker context ls 无法执行：\(error)"
            ))
        }
    }

    /// 多个上下文指向同一端点（例如别名）时只统计第一个，避免重复计数与重复清理。
    static func uniqueByEndpoint(_ contexts: [DockerContextInfo]) -> [DockerContextInfo] {
        var seen: Set<String> = []
        return contexts.filter { context in
            context.endpoint.isEmpty || seen.insert(context.endpoint).inserted
        }
    }

    private func scan(context: DockerContextInfo, docker: String) async throws -> Outcome {
        let issuePath = ContainerRuntimeItem.contextPath(context.name)
        let usage: DockerDiskUsage
        do {
            let output = try await shell.run(
                docker,
                arguments: ["--context", context.name, "system", "df", "--format", "json"]
            )
            guard output.isSuccess else {
                return stopped(context, issuePath: issuePath, detail: Self.summary(of: output))
            }
            usage = try DockerOutputParser.diskUsage(from: output.stdout)
        } catch is CancellationError {
            throw CancellationError()
        } catch let timeout as ShellCommandTimeoutError {
            return Outcome(issues: [Self.timeoutIssue(path: issuePath, timeout)])
        } catch let error as DockerOutputParser.ParseError {
            return Outcome(issues: [ScanIssue(
                path: issuePath,
                reason: .readFailed,
                message: "无法解析 docker system df 输出：\(error)"
            )])
        } catch {
            return stopped(context, issuePath: issuePath, detail: "\(error)")
        }
        return try await items(for: context, usage: usage, docker: docker)
    }

    private func items(for context: DockerContextInfo, usage: DockerDiskUsage, docker: String) async throws -> Outcome {
        var outcome = Outcome()
        let sized: [(ContainerPruneAction, Int64)] = [
            (.buildCache, usage.buildCacheReclaimable),
            (.unusedImages, usage.imagesReclaimable),
            (.stoppedContainers, usage.containersReclaimable),
        ]
        for (action, size) in sized where size > 0 {
            outcome.items.append(ContainerRuntimeItem.actionItem(context: context, action: action, size: size))
        }
        if usage.imagesReclaimable > 0 {
            switch try await danglingImageBytes(context: context, docker: docker) {
            case let .success(bytes) where bytes > 0:
                outcome.items.append(ContainerRuntimeItem.actionItem(
                    context: context,
                    action: .danglingImages,
                    size: bytes
                ))
            case .success:
                break
            case let .failure(issue):
                outcome.issues.append(issue)
            }
        }
        if usage.volumesSize > 0 {
            outcome.items.append(ContainerRuntimeItem.volumesItem(context: context, usage: usage))
        }
        return outcome
    }

    private func danglingImageBytes(context: DockerContextInfo, docker: String) async throws -> Lookup<Int64> {
        let issuePath = ContainerRuntimeItem.contextPath(context.name)
        do {
            let output = try await shell.run(
                docker,
                arguments: ["--context", context.name, "system", "df", "-v", "--format", "json"]
            )
            guard output.isSuccess else {
                return .failure(ScanIssue(
                    path: issuePath,
                    reason: .readFailed,
                    message: "无法统计悬空镜像：\(Self.summary(of: output))"
                ))
            }
            return .success(try DockerOutputParser.danglingImageBytes(from: output.stdout))
        } catch is CancellationError {
            throw CancellationError()
        } catch let timeout as ShellCommandTimeoutError {
            return .failure(Self.timeoutIssue(path: issuePath, timeout))
        } catch {
            return .failure(ScanIssue(
                path: issuePath,
                reason: .readFailed,
                message: "无法统计悬空镜像：\(error)"
            ))
        }
    }

    private func stopped(_ context: DockerContextInfo, issuePath: String, detail: String) -> Outcome {
        Outcome(
            items: [ContainerRuntimeItem.stoppedItem(context: context)],
            issues: [ScanIssue(
                path: issuePath,
                reason: .runtimeUnavailable,
                message: "\(context.runtime.displayName) 上下文 \(context.name) 无法连接（未运行？）：\(detail)"
            )]
        )
    }

    /// docker 在时限内未返回（daemon 可能卡住）：只跳过该命令所属的位置。
    static func timeoutIssue(path: String, _ error: ShellCommandTimeoutError) -> ScanIssue {
        ScanIssue(
            path: path,
            reason: .timedOut,
            message: "docker 在 \(ShellCommandTimeoutError.seconds(error.timeout)) 秒内未响应（daemon 可能卡住），已跳过：\(error.command)"
        )
    }

    static func summary(of output: ShellOutput) -> String {
        let text = output.stderr.isEmpty ? output.stdout : output.stderr
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = trimmed.split(separator: "\n").first.map(String.init) ?? ""
        return firstLine.isEmpty ? "退出码 \(output.exitCode)" : firstLine
    }
}
