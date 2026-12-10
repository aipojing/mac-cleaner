import ArgumentParser
import Darwin
import Foundation
import MacCleanerCore

public struct CleanCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "clean",
        abstract: "执行磁盘清理"
    )

    @Flag(name: .long, help: "清理开发者缓存")
    var devCaches: Bool = false

    @Flag(name: .long, help: "清理 iOS 模拟器")
    var simulators: Bool = false

    @Flag(name: .long, help: "清理 Xcode 缓存")
    var xcode: Bool = false

    @Flag(name: .long, help: "清理 AI 工具缓存")
    var aiCaches: Bool = false

    @Flag(name: .long, help: "清理应用缓存")
    var appCaches: Bool = false

    @Flag(name: .long, help: "清理主目录大文件（用户数据，只能显式指定，--all 不包含）")
    var largeFiles: Bool = false

    @Flag(name: .long, help: "清理项目构建产物（target/node_modules/.venv 等，只能显式指定，--all 不包含）")
    var projectArtifacts: Bool = false

    @Option(name: .long, help: "项目构建产物：只纳入最近 N 天无活动的项目（默认 7，0 表示全部）")
    var staleDays: Int?

    @Flag(name: .long, help: "项目构建产物：Rust 项目只清理 incremental 增量编译缓存，不删整个 target")
    var incrementalOnly: Bool = false

    @Option(name: .long, help: "项目构建产物扫描根（绝对路径，可重复；只覆盖本次运行，不写入配置）")
    var projectRoot: [String] = []

    @Flag(name: .long, help: "扫描并清理所有候选（不含大文件、项目构建产物等模块；执行前仍需确认）")
    var all: Bool = false

    @Option(name: .long, help: "使用清理方案（开发环境瘦身/发版前清理/日志清理）")
    var profile: String?

    @Flag(name: .long, help: "列出所有可用清理方案")
    var listProfiles: Bool = false

    @Flag(name: .long, help: "跳过确认提问，仍打印每条路径、大小和去向")
    var yes: Bool = false

    @Flag(name: .long, help: "预览模式，不实际删除")
    var dryRun: Bool = false

    public init() {}

    /// --all 与"所有模块"方案的默认范围：排除大文件等用户数据模块与项目构建产物。
    /// 大文件只能由用户通过 --large-files、项目构建产物只能通过
    /// --project-artifacts 显式指定。
    /// （重复文件模块未在 CLI 注册表中，天然不会被解析到。）
    static let defaultCleanModules: [ModuleIdentifier] =
        ModuleIdentifier.allCases.filter { $0 != .largeFiles && $0 != .projectArtifacts }

    public func validate() throws {
        let explicitFlags = [devCaches, simulators, xcode, aiCaches, appCaches, largeFiles, projectArtifacts]
            .contains(true)

        let usesProjectOptions = staleDays != nil || incrementalOnly || !projectRoot.isEmpty
        if usesProjectOptions, !projectArtifacts {
            throw ValidationError("--stale-days、--incremental-only、--project-root 只能与 --project-artifacts 一起使用")
        }
        if let staleDays, staleDays < 0 {
            throw ValidationError("--stale-days 不能为负数")
        }

        if listProfiles, explicitFlags || all || profile != nil || yes || dryRun {
            throw ValidationError("--list-profiles 不能与其它选项同时使用")
        }
        if all, explicitFlags {
            throw ValidationError("--all 不能与单模块 flag 同时使用（大文件请单独使用 --large-files）")
        }
        if all, profile != nil {
            throw ValidationError("--all 不能与 --profile 同时使用")
        }
        if profile != nil, explicitFlags {
            throw ValidationError("--profile 不能与单模块 flag 同时使用")
        }
    }

    public mutating func run() async throws {
        // 列出可用方案
        if listProfiles {
            printProfiles()
            return
        }

        // 使用清理方案
        if let profileName = profile {
            let allProfiles = CleaningProfile.builtInProfiles
            guard let selectedProfile = allProfiles.first(where: { $0.name == profileName }) else {
                throw ValidationError(
                    "未找到方案「\(profileName)」。可用方案: \(allProfiles.map(\.name).joined(separator: "、"))"
                )
            }

            // 方案里出现未识别的模块名时明确报错，而不是静默丢弃
            let knownIDs = Set(ModuleIdentifier.allCases.map(\.rawValue))
            let unknownIDs = (selectedProfile.moduleIDs ?? []).filter { !knownIDs.contains($0) }
            guard unknownIDs.isEmpty else {
                throw ValidationError(
                    "方案「\(profileName)」包含未识别的模块: \(unknownIDs.joined(separator: ", "))"
                )
            }

            print("\(ANSIStyle.bold)📋 使用方案: \(selectedProfile.name)\(ANSIStyle.reset)")
            print("  \(selectedProfile.description)\n")

            // "所有模块"的方案同样排除大文件等用户数据模块
            let targetModules = selectedProfile.filterModules(Self.defaultCleanModules)
            try await runCleaning(targetModules: targetModules)
            return
        }

        let targetModules: [ModuleIdentifier]
        if all {
            targetModules = Self.defaultCleanModules
        } else {
            var ids: [ModuleIdentifier] = []
            if devCaches { ids.append(.developerCaches) }
            if simulators { ids.append(.iosSimulators) }
            if xcode { ids.append(.xcode) }
            if aiCaches { ids.append(.aiToolCaches) }
            if appCaches { ids.append(.applicationCaches) }
            if projectArtifacts { ids.append(.projectArtifacts) }
            if largeFiles { ids.append(.largeFiles) }

            // 不再默认扫描并清理所有模块：必须显式指定
            guard !ids.isEmpty else {
                throw ValidationError("请指定模块或 --all")
            }
            targetModules = ids
        }

        try await runCleaning(targetModules: targetModules)
    }

    // MARK: - 共享编排

    /// 扫描 → 排除过滤 → 确认 → 逐模块清理 → 汇总的统一流程。
    /// 单模块清理抛错不中断批次：记录失败并继续，最终以非零退出码结束。
    private mutating func runCleaning(targetModules: [ModuleIdentifier]) async throws {
        let modules = ModuleRegistry.modules(
            for: targetModules,
            homeDirectory: CLIEnvironment.isolatedHome,
            projectRoots: CLIEnvironment.projectRoots(projectRoot),
            projectIncrementalMinimumSize: CLIEnvironment.projectIncrementalMinimumSize
        ).filter { $0.isAvailable() }
        guard !modules.isEmpty else {
            print("没有可用的清理模块")
            return
        }

        print("\(ANSIStyle.bold)🔍 扫描中...\(ANSIStyle.reset)\n")

        // 统一扫描入口：共享 ScanContext，模块级有界并发
        let coordinator = ScanCoordinator(modules: modules)
        let scanned = try await coordinator.scan()

        var allItems: [CleanableItem] = []
        let filter = ScanResultFilter(exclusionManager: ExclusionManager.shared)
        for result in scanned {
            let filtered = await filter.apply(to: result)
            // CLI 没有逐项确认界面，只让具备批量资格的候选进入确认与清理集合。
            // 普通应用缓存中的系统、共享和未知归属仍由扫描完整展示，但只能
            // 回到图形界面显式逐项勾选，--yes 不能绕过该边界。
            let eligibleItems = filtered.items.filter(CleanupSelectionPolicy.isBulkEligible)
            let skippedCount = filtered.items.count - eligibleItems.count
            let selectedItems = selectProjectArtifacts(eligibleItems)
            allItems.append(contentsOf: selectedItems)
            print("  扫描 \(filtered.module.displayName)... \(ANSIStyle.green)✔\(ANSIStyle.reset) \(filtered.items.count) 项候选")
            if skippedCount > 0 {
                let skippedKind = CleanupSelectionPolicy.guiOnlyItemsDescription(for: filtered.module)
                print("    已跳过 \(skippedCount) 项\(skippedKind)（需在图形界面逐项确认）")
            }
            if filtered.module == .projectArtifacts {
                print("    按活动时间与范围筛选后纳入 \(selectedItems.count) 项（\(projectSelectionDescription)）")
            }
        }
        CLIEnvironment.printIssues(scanned)

        if allItems.isEmpty {
            print("\n\(ANSIStyle.green)✨ 没有需要清理的项目\(ANSIStyle.reset)")
            return
        }

        // --yes 只跳过确认提问。真实清理仍先打印路径、大小和去向。
        let shouldProceed = ConfirmationPrompt.showSummaryAndConfirm(
            items: allItems,
            dryRun: dryRun,
            skipConfirmation: yes
        )
        guard shouldProceed else {
            print("\n已取消")
            return
        }

        try await cleanSelectedItems(allItems, modules: modules, dryRun: dryRun)
    }

    /// 按 `ModuleIdentifier.allCases` 清理。整模块抛错时条目记为失败并继续。
    /// 汇总后若有模块级错误或任一条目失败，逐条打印路径和原因并以非零退出码结束。
    /// 用户中断仍返回 130。
    private func cleanSelectedItems(
        _ items: [CleanableItem],
        modules: [any CleanerModule],
        dryRun: Bool
    ) async throws {
        print("\n\(ANSIStyle.bold)🧹 开始清理...\(ANSIStyle.reset)\n")
        CleanupInterrupt.shared.reset()
        let interruptSource = Self.installCleanupInterrupt()
        defer {
            interruptSource.cancel()
            CleanupInterrupt.shared.reset()
        }
        let outcome = try await ModuleCleanupBatch.run(
            items: items,
            modules: modules,
            dryRun: dryRun,
            exclusions: ExclusionManager.shared,
            notify: { notice in
                Self.printCleanProgress(notice)
            }
        )

        print("")
        if dryRun {
            print("\(ANSIStyle.yellow)⚠ 试运行模式 — 以上操作未实际执行\(ANSIStyle.reset)")
        } else {
            print("\(ANSIStyle.green)✨ 清理完成\(ANSIStyle.reset)")
        }
        for line in ModuleCleanupBatch.summaryLines(
            for: outcome,
            dryRun: dryRun,
            formatSize: ANSIStyle.coloredSize
        ) {
            print(line)
        }

        let failureLines = CleanupCLIPresentation.failureLines(
            for: CleanupRunFacts(reports: outcome.reports, dryRun: dryRun)
        )
        if !failureLines.isEmpty {
            print("\n\(ANSIStyle.red)以下条目失败:\(ANSIStyle.reset)")
            for line in failureLines {
                print("  \(ANSIStyle.red)✘\(ANSIStyle.reset) \(line)")
            }
        }

        if CleanupInterrupt.shared.isInterrupted {
            print("\n\(ANSIStyle.yellow)已中断，未开始的条目保持原样\(ANSIStyle.reset)")
            throw ExitCode(130)
        }

        if !outcome.moduleErrors.isEmpty {
            print("\n\(ANSIStyle.red)以下模块清理失败:\(ANSIStyle.reset)")
            for failure in outcome.moduleErrors {
                print("  \(ANSIStyle.red)✘\(ANSIStyle.reset) \(failure.module.displayName): \(failure.message)")
            }
        }
        if ModuleCleanupBatch.hasFailures(outcome) {
            throw ExitCode.failure
        }
    }

    private static func installCleanupInterrupt() -> DispatchSourceSignal {
        signal(SIGINT, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        source.setEventHandler {
            CleanupInterrupt.shared.interrupt()
        }
        source.resume()
        return source
    }

    private static func printCleanProgress(_ notice: ModuleCleanupNotice) {
        switch notice {
        case .willClean(_, _, let displayName):
            print("  清理 \(displayName)...", terminator: "")
            fflush(stdout)
        case let .didClean(report, errorMessage):
            if let errorMessage {
                print(" \(ANSIStyle.red)✘ 失败: \(errorMessage)\(ANSIStyle.reset)")
            } else if report.failureCount > 0 {
                print(
                    " \(ANSIStyle.yellow)⚠\(ANSIStyle.reset) \(report.successCount) 成功, \(report.failureCount) 失败"
                )
            } else {
                print(" \(ANSIStyle.green)✔\(ANSIStyle.reset)")
            }
        }
    }

    // MARK: - 项目构建产物筛选

    private var effectiveStaleDays: Int {
        staleDays ?? ProjectArtifactSelection.defaultStaleDays
    }

    private var projectSelectionDescription: String {
        let scope = effectiveStaleDays == 0 ? "全部" : "\(effectiveStaleDays) 天以上无活动"
        return incrementalOnly ? "\(scope)，Rust 仅 incremental" : scope
    }

    /// 项目构建产物条目按 --stale-days / --incremental-only 筛选；其它模块原样通过。
    private func selectProjectArtifacts(_ items: [CleanableItem]) -> [CleanableItem] {
        ProjectArtifactSelection.select(
            items,
            staleDays: effectiveStaleDays,
            incrementalOnly: incrementalOnly
        )
    }

    // MARK: - 清理方案

    private func printProfiles() {
        print("\(ANSIStyle.bold)可用清理方案:\(ANSIStyle.reset)\n")
        for p in CleaningProfile.builtInProfiles {
            let modules = p.moduleIDs?.joined(separator: ", ") ?? "所有模块（不含大文件、项目构建产物）"
            print("  \(ANSIStyle.bold)\(p.name)\(ANSIStyle.reset)")
            print("    \(p.description)")
            print("    模块: \(modules)")
            print("")
        }
        print("使用方式: mac-cleaner clean --profile \"方案名称\"")
    }
}
