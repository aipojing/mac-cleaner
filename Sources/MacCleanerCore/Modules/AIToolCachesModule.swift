import Foundation

public struct AIToolCachesModule: CleanerModule {
    public let identifier = ModuleIdentifier.aiToolCaches
    public let displayName = "AI 工具缓存"
    public let description = "AI 编程助手和智能工具的本地缓存"

    private let scanner = DiskScanner()
    private let home: String

    private struct AITool {
        let name: String
        let tag: String
        /// 纯缓存路径
        let cachePaths: [String]
        /// 含用户数据的路径：展示时标注“含数据”，不进入批量清理，删除仍进废纸篓。
        let dataPaths: [String]

        init(name: String, tag: String, cachePaths: [String], dataPaths: [String] = []) {
            self.name = name
            self.tag = tag
            self.cachePaths = cachePaths
            self.dataPaths = dataPaths
        }
    }

    private var tools: [AITool] {
        Self.makeTools(home: home)
    }

    /// 工具清单按 home 参数生成，保证扫描与删除策略使用同一份根目录来源。
    private static func makeTools(home: String) -> [AITool] {
        [
            // --- AI IDE / 编辑器 ---
            AITool(name: "Cursor", tag: "cursor", cachePaths: [
                "\(home)/.cursor/Cache",
                "\(home)/.cursor/CachedData",
                "\(home)/.cursor/CachedExtensions",
                "\(home)/.cursor/CachedExtensionVSIXs",
                "\(home)/Library/Caches/com.todesktop.230313mzl4w4u92",
            ]),
            AITool(name: "Trae", tag: "trae", cachePaths: [
                "\(home)/Library/Caches/Trae",
            ], dataPaths: [
                "\(home)/.trae",
            ]),
            AITool(name: "Windsurf", tag: "windsurf", cachePaths: [
                "\(home)/Library/Caches/Windsurf",
            ], dataPaths: [
                "\(home)/.codeium",
            ]),
            AITool(name: "Void", tag: "void", cachePaths: [
                "\(home)/Library/Caches/Void",
            ]),
            AITool(name: "Zed AI", tag: "zed", cachePaths: [
                "\(home)/.config/zed/languages",
                "\(home)/Library/Caches/dev.zed.Zed",
            ]),

            // --- IDE 插件 / 编程助手 ---
            AITool(name: "GitHub Copilot", tag: "copilot", cachePaths: [], dataPaths: [
                "\(home)/.copilot",
            ]),
            AITool(name: "通义灵码", tag: "lingma", cachePaths: [], dataPaths: [
                "\(home)/.lingma",
            ]),
            AITool(name: "豆包 MarsCode", tag: "doubao", cachePaths: [
                "\(home)/Library/Caches/Doubao",
            ]),
            AITool(name: "Tabnine", tag: "tabnine", cachePaths: [], dataPaths: [
                "\(home)/.tabnine",
            ]),
            AITool(name: "Codeium", tag: "codeium", cachePaths: [], dataPaths: [
                "\(home)/.codeium",
            ]),
            AITool(name: "Amazon Q", tag: "amazonq", cachePaths: [
                "\(home)/Library/Caches/com.amazon.codewhisperer",
            ]),
            AITool(name: "Sourcegraph Cody", tag: "cody", cachePaths: [], dataPaths: [
                "\(home)/.sourcegraph",
            ]),
            AITool(name: "Continue", tag: "continue", cachePaths: [], dataPaths: [
                "\(home)/.continue",
            ]),
            AITool(name: "Supermaven", tag: "supermaven", cachePaths: [], dataPaths: [
                "\(home)/.supermaven",
            ]),
            AITool(name: "Qoder", tag: "qoder", cachePaths: [], dataPaths: [
                "\(home)/.qoder",
            ]),
            AITool(name: "Augment", tag: "augment", cachePaths: [], dataPaths: [
                "\(home)/.augment",
            ]),

            // --- 终端 AI 工具 ---
            // Claude Code 的项目会话与 Codex 的工作树 / 工作产出 / 会话由
            // AIToolDataScanner 按条目列出（见 AIToolDataLayout）；
            // ~/.claude、~/.codex 整目录含配置，不暴露。
            AITool(name: "OpenAI Codex CLI", tag: "codex", cachePaths: [
                "\(home)/.codex/cache",
                "\(home)/.cache/codex-runtimes",
            ]),
            AITool(name: "Gemini CLI", tag: "gemini", cachePaths: [
                "\(home)/.gemini/cache",
            ]),
            AITool(name: "Aider", tag: "aider", cachePaths: [
                "\(home)/.aider/caches",
            ]),

            // --- AI 桌面应用 ---
            AITool(name: "ChatGPT", tag: "chatgpt", cachePaths: [
                "\(home)/Library/Caches/com.openai.chat",
            ]),
            AITool(name: "Claude Desktop", tag: "claude-desktop", cachePaths: [
                "\(home)/Library/Caches/com.anthropic.claudefordesktop",
            ]),
            AITool(name: "Ollama", tag: "ollama", cachePaths: [], dataPaths: [
                "\(home)/.ollama",
            ]),
            AITool(name: "LM Studio", tag: "lmstudio", cachePaths: [
                "\(home)/Library/Caches/ai.elementlabs.LMStudio",
            ], dataPaths: [
                "\(home)/.cache/lm-studio",
            ]),
        ]
    }

    /// 删除策略使用的允许根目录：manifest 中的每一条 cachePaths 与 dataPaths，
    /// 加上按条目列出的数据容器（`AIToolDataLayout.allowedRoots`）。
    /// manifest 是扫描与执行的唯一根目录来源，不能由 AI 或响应内容扩展。
    static func homeRoots(home: String) -> [String] {
        manifestPaths(home: home) + AIToolDataLayout(home: home).allowedRoots
    }

    /// 整目录条目（manifest 里的 cachePaths 与 dataPaths）。
    static func manifestPaths(home: String) -> [String] {
        makeTools(home: home).flatMap { $0.cachePaths + $0.dataPaths }
    }

    /// manifest 中含用户数据的整目录。这些条目不进入批量清理。
    public static func dataPaths(home: String) -> [String] {
        makeTools(home: home).flatMap(\.dataPaths)
    }

    /// git status 的默认时限（扫描期间的只读命令）。
    public static let defaultGitStatusTimeout: Duration = .seconds(15)

    private let identityProvider: any FileIdentityProviding
    private let deletionExecutor: any SecureDeletionExecuting
    private let shell: any ShellExecutor
    private let gitStatusTimeout: Duration

    /// - Parameter shell: 外部命令执行器（`git status` / `git worktree remove`）。nil 时：
    ///   真实主目录用 `ProcessRunner`；替代主目录（隔离运行）按命令不可用处理。
    public init(
        homeDirectory: URL? = nil,
        identityProvider: any FileIdentityProviding = POSIXFileIdentityProvider(),
        shell: (any ShellExecutor)? = nil
    ) {
        self.init(
            homeDirectory: homeDirectory,
            identityProvider: identityProvider,
            shell: shell,
            deletionExecutor: SecureDeletionExecutor()
        )
    }

    /// - Parameter deletionExecutor: 删除执行器；测试注入夹具内的“废纸篓”。
    init(
        homeDirectory: URL?,
        identityProvider: any FileIdentityProviding = POSIXFileIdentityProvider(),
        shell: (any ShellExecutor)? = nil,
        deletionExecutor: any SecureDeletionExecuting,
        gitStatusTimeout: Duration = AIToolCachesModule.defaultGitStatusTimeout
    ) {
        self.home = homeDirectory?.path ?? DiskScanner.homeDirectory
        self.identityProvider = identityProvider
        self.shell = shell ?? (homeDirectory == nil ? ProcessRunner() : UnavailableShellExecutor())
        self.deletionExecutor = deletionExecutor
        self.gitStatusTimeout = gitStatusTimeout
    }

    private var layout: AIToolDataLayout { AIToolDataLayout(home: home) }

    public var directorySizeRoots: [String] {
        Self.manifestPaths(home: home) + layout.snapshotRoots
    }

    public func isAvailable() -> Bool {
        let paths = Self.manifestPaths(home: home) + layout.allowedRoots
        return paths.contains { scanner.directoryExists(at: $0) }
    }

    public func scan(context: ScanContext) async throws -> ScanResult {
        let start = Date()

        // 顺序型模块：整个元数据读取过程占用一个文件任务许可，
        // 保证全局文件任务并发受 context 上限约束。
        return try await context.fileTaskLimiter.withPermit {
            var items: [CleanableItem] = []
            // Windsurf/Codeium 等 manifest 条目可能指向同一规范化路径。
            // 两个候选的业务语义保留，但单次扫描只请求一次测量。
            var measurements: [String: Int64] = [:]

            for tool in tools {
                // 纯缓存路径
                for path in tool.cachePaths {
                    if let item = try await makeItem(
                        tool: tool, path: path, isDataPath: false,
                        context: context, measurements: &measurements
                    ) {
                        items.append(item)
                    }
                }
                // 含用户数据路径：显示名标注“含数据”
                for path in tool.dataPaths {
                    if let item = try await makeItem(
                        tool: tool, path: path, isDataPath: true,
                        context: context, measurements: &measurements
                    ) {
                        items.append(item)
                    }
                }
            }

            let data = try await dataScanner.scan(context: context)
            return ScanResult(
                module: .aiToolCaches,
                items: await context.recordIdentities(of: items + data.items),
                scanDuration: Date().timeIntervalSince(start),
                issues: data.issues.sorted { $0.path < $1.path }
            )
        }
    }

    private var dataScanner: AIToolDataScanner {
        AIToolDataScanner(
            layout: layout,
            statusChecker: CodexWorktreeStatusChecker(
                shell: TimeoutShellExecutor(base: shell, timeout: gitStatusTimeout)
            )
        )
    }

    private func makeItem(
        tool: AITool,
        path: String,
        isDataPath: Bool,
        context: ScanContext,
        measurements: inout [String: Int64]
    ) async throws -> CleanableItem? {
        guard scanner.directoryExists(at: path) else { return nil }
        let normalizedPath = TraversalRootPlanner.normalized(path)
        let size: Int64
        if let cached = measurements[normalizedPath] {
            size = cached
        } else {
            size = try await context.directoryMeasurement(at: normalizedPath).allocatedBytes
            measurements[normalizedPath] = size
        }
        guard size > 0 else { return nil }

        let dirName = (path as NSString).lastPathComponent
        let suffix = isDataPath ? " (含数据)" : ""
        var tags = ["cache", "ai-tool", tool.tag]
        if isDataPath {
            tags.append(AIToolDataTags.toolData)
        }
        return CleanableItem(
            path: path,
            displayName: "\(tool.name) (\(dirName))\(suffix)",
            size: size,
            category: .aiToolCaches,
            subcategory: tool.tag,
            evidenceTags: tags
        )
    }

    // MARK: - 清理

    public func clean(items: [CleanableItem], dryRun: Bool) async throws -> CleanupReport {
        // 删除前重新校验：只接受 manifest 整目录条目与符合数据形状的条目
        let manifest = Set(Self.manifestPaths(home: home).map(TraversalRootPlanner.normalized))
        var accepted: [CleanableItem] = []
        var worktrees: [CleanableItem] = []
        var rejected: [FailedItem] = []
        for item in items {
            let kind = layout.kind(of: item.path)
            if kind == .codexWorktree {
                worktrees.append(item)
            } else if kind != nil || manifest.contains(TraversalRootPlanner.normalized(item.path)) {
                accepted.append(item)
            } else {
                rejected.append(FailedItem(
                    path: item.path,
                    error: "路径不是 AI 工具模块列出的条目，已拒绝删除",
                    reason: .unsafeTarget,
                    expectedSize: item.size
                ))
            }
        }

        // 使用废纸篓，用户可恢复误删
        let report = deleter.delete(items: accepted, module: .aiToolCaches, dryRun: dryRun, useTrash: true)
        let worktreeOutcome = await CodexWorktreeCleaner(shell: shell, deleter: deleter)
            .clean(items: worktrees, dryRun: dryRun)
        return CleanupReport(
            module: .aiToolCaches,
            deletedItems: report.deletedItems + worktreeOutcome.deleted,
            failedItems: rejected + report.failedItems + worktreeOutcome.failed,
            dryRun: dryRun,
            notes: worktreeOutcome.notes
        )
    }

    private var deleter: Deleter {
        Deleter(
            policyCatalog: DeletionPolicyCatalog(home: home),
            identityProvider: identityProvider,
            executor: deletionExecutor
        )
    }
}
