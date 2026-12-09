import SwiftUI
import AppKit
import MacCleanerCore

struct ContentView: View {
    @Binding var onScanRequested: () -> Void
    @Binding var newScanDisabled: Bool
    let environment: AppEnvironment
    var scheduledResults: ScheduledResultHandoff?

    @State private var screen: Screen = .scan
    @State private var scanVM = ScanViewModel()
    @State private var resultsVM: ResultsViewModel?
    @State private var cleanupVM = CleanupViewModel()
    @State private var showCleanup = false
    @State private var showCleanConfirm = false
    @State private var showScanConfirm = false
    @State private var pendingScan: PendingScan?
    @State private var permission = ScanPermissionCoordinator()
    @State private var pendingCleanItems: [CleanableItem] = []
    @State private var appUninstallerVM = AppUninstallerViewModel(
        snapshotCache: ApplicationScanSnapshotCacheStore()
    )
    @State private var duplicateFinderVM = DuplicateFinderViewModel(exclusions: ExclusionManager.shared)
    @State private var diskVizVM = DiskVisualizationViewModel()
    @State private var activityMonitorVM: ActivityMonitorViewModel

    init(
        onScanRequested: Binding<() -> Void>,
        newScanDisabled: Binding<Bool>,
        environment: AppEnvironment
    ) {
        _onScanRequested = onScanRequested
        _newScanDisabled = newScanDisabled
        self.environment = environment
        _activityMonitorVM = State(initialValue: ActivityMonitorViewModel(
            aiService: environment.aiService,
            subjectFactory: environment.subjectFactory
        ))
        self.scheduledResults = nil
    }

    init(
        onScanRequested: Binding<() -> Void>,
        newScanDisabled: Binding<Bool>,
        environment: AppEnvironment,
        scheduledResults: ScheduledResultHandoff
    ) {
        self.init(
            onScanRequested: onScanRequested,
            newScanDisabled: newScanDisabled,
            environment: environment
        )
        self.scheduledResults = scheduledResults
    }

    enum Screen: Equatable {
        case scan
        case summary
        case results
        case appUninstaller
        case duplicateFinder
        case diskVisualization
        case activityMonitor
        case aiSettings
    }

    var body: some View {
        Group {
            switch screen {
            case .scan:
                ScanView(
                    viewModel: scanVM,
                    onNavigate: { key in
                        switch key {
                        case "appUninstaller": screen = .appUninstaller
                        case "duplicateFinder": screen = .duplicateFinder
                        case "diskVisualization": screen = .diskVisualization
                        case "activityMonitor": screen = .activityMonitor
                        case "aiSettings": screen = .aiSettings
                        default: break
                        }
                    },
                    onRequestStandardScan: { requestScan(.standard) },
                    onRequestLargeFileScan: { requestScan(.largeFiles($0)) }
                )

            case .summary:
                ScanSummaryView(
                    results: scanVM.results,
                    onViewDetails: {
                        resultsVM = ResultsDetailReuse.viewModel(existing: resultsVM) {
                            makeResultsViewModel(results: scanVM.results)
                        }
                        screen = .results
                    },
                    onRescan: { requestScan(.standard) },
                    hasFullDiskAccess: permission.hasFullDiskAccess,
                    onNavigate: { key in
                        switch key {
                        case "appUninstaller": screen = .appUninstaller
                        case "duplicateFinder": screen = .duplicateFinder
                        case "diskVisualization": screen = .diskVisualization
                        case "activityMonitor": screen = .activityMonitor
                        default: break
                        }
                    }
                )

            case .results:
                if let resultsVM {
                    ResultsView(
                        viewModel: resultsVM,
                        onClean: { items in
                            pendingCleanItems = items
                            showCleanConfirm = true
                        },
                        onBack: { screen = .summary }
                    )
                }

            case .appUninstaller:
                AppUninstallerView(
                    viewModel: appUninstallerVM,
                    onBack: returnFromTool
                )

            case .duplicateFinder:
                DuplicateFinderView(
                    viewModel: duplicateFinderVM,
                    onBack: returnFromTool
                )

            case .diskVisualization:
                DiskVisualizationView(
                    viewModel: diskVizVM,
                    onBack: returnFromTool
                )

            case .activityMonitor:
                ActivityMonitorView(
                    viewModel: activityMonitorVM,
                    onBack: returnFromTool,
                    onOpenSettings: { screen = .aiSettings }
                )

            case .aiSettings:
                AISettingsView(
                    viewModel: environment.aiSettingsViewModel,
                    onBack: returnFromTool
                )
            }
        }
        .frame(minWidth: 700, minHeight: 500)
        // 全局字号上调一档：所有语义字体（caption/callout/body…）随 Dynamic Type 放大
        .dynamicTypeSize(.large)
        .onChange(of: scanVM.phase) { _, newPhase in
            // 仅在用户仍停留在扫描页时自动跳转；
            // 扫描期间进入其他功能页（活动监视器、磁盘可视化等）不打断。
            if newPhase == .done, screen == .scan {
                screen = .summary
            }
        }
        .sheet(isPresented: $showCleanConfirm) {
            CleanupConfirmationSheet(
                items: pendingCleanItems,
                allKnownItems: resultsVM?.allItems ?? pendingCleanItems,
                onConfirm: {
                    showCleanConfirm = false
                    LastCleanupSelectionStore().record(items: pendingCleanItems, dryRun: false)
                    cleanupVM.reset()
                    cleanupVM.clean(items: pendingCleanItems)
                    showCleanup = true
                },
                onPreview: {
                    showCleanConfirm = false
                    cleanupVM.reset()
                    cleanupVM.clean(items: pendingCleanItems, dryRun: true)
                    showCleanup = true
                },
                onCancel: { showCleanConfirm = false }
            )
        }
        .onAppear {
            onScanRequested = { requestScan(.standard) }
            refreshNewScanLock()
            permission.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permission.refresh()
        }
        .sheet(isPresented: Binding(
            get: { permission.isGuidePresented },
            set: { permission.isGuidePresented = $0 }
        )) {
            PermissionGuideView(
                onGranted: { permission.refresh() },
                onContinue: { continueWithoutFullDiskAccess() }
            )
        }
        .onChange(of: showCleanup) { _, _ in refreshNewScanLock() }
        .onChange(of: cleanupVM.state) { _, _ in refreshNewScanLock() }
        .confirmationDialog("开始新的扫描？", isPresented: $showScanConfirm, titleVisibility: .visible) {
            Button("开始扫描", role: .destructive) { performPendingScan() }
            Button("取消", role: .cancel) { pendingScan = nil }
        } message: {
            Text("当前扫描或已勾选的结果会被丢弃。")
        }
        .onChange(of: scheduledResults?.generation) { _, _ in
            guard let results = scheduledResults?.results else { return }
            adoptScheduledResults(results)
        }
        .alert("结果已超过 24 小时", isPresented: Binding(
            get: { scheduledResults?.promptRescan ?? false },
            set: { scheduledResults?.promptRescan = $0 }
        )) {
            Button("重新扫描") { requestScan(.standard) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("后台扫描结果已过期，需要重新扫描后才能查看。")
        }
        .sheet(isPresented: $showCleanup) {
            CleanupView(viewModel: cleanupVM) {
                showCleanup = false
                applyFinishedCleanup()
            }
        }
    }

    private func makeResultsViewModel(results: [ScanResult]) -> ResultsViewModel {
        ResultsViewModel(
            results: results,
            aiService: environment.aiService,
            subjectFactory: environment.subjectFactory,
            lastSelection: LastCleanupSelectionPreference.isEnabled()
                ? LastCleanupSelectionStore()
                : nil
        )
    }

    /// 菜单栏「查看」交出 24 小时内的后台结果，不启动新的磁盘扫描。
    private func adoptScheduledResults(_ results: [ScanResult]) {
        scanVM.results = results
        resultsVM = makeResultsViewModel(results: results)
        let wasScanning = scanVM.isScanning
        screen = .results
        if !wasScanning {
            scanVM.phase = .done
        }
    }

    private func requestScan(_ kind: PendingScan) {
        pendingScan = kind
        switch ScanRequestGate.decision(
            hasSelection: (resultsVM?.selectedCount ?? 0) > 0,
            isScanning: scanVM.isScanning
        ) {
        case .start:
            performPendingScan()
        case .needsConfirmation:
            showScanConfirm = true
        }
    }

    private func performPendingScan() {
        showScanConfirm = false
        guard permission.allowScan() else { return }
        beginPendingScan()
    }

    private func continueWithoutFullDiskAccess() {
        guard permission.continueAnyway() else { return }
        beginPendingScan()
    }

    private func beginPendingScan() {
        let kind = pendingScan ?? .standard
        pendingScan = nil
        rescan()
        switch kind {
        case .standard:
            scanVM.startStandardScan()
        case .largeFiles(let minimum):
            scanVM.startLargeFileScan(minimumAllocatedSize: minimum)
        }
    }

    private func refreshNewScanLock() {
        let cleaning: Bool
        if case .cleaning = cleanupVM.state {
            cleaning = true
        } else {
            cleaning = false
        }
        newScanDisabled = showCleanup || cleaning
    }

    private func rescan() {
        resultsVM = nil
        screen = .scan
        scanVM.reset()
    }

    /// 清理面板关闭后留在结果页。成功条目从结果中移除，失败则保持原列表。
    private func applyFinishedCleanup() {
        guard case .done = cleanupVM.state else { return }
        resultsVM?.applyCleanupReports(cleanupVM.completedReports)
        if let updated = resultsVM?.results {
            scanVM.results = updated
        }
    }

    /// 从其他功能页返回时，保留后台扫描的真实状态：扫描中继续展示进度；
    /// 若扫描已在后台结束则直接展示摘要，避免回到看似空闲的首页。
    func returnFromTool() {
        screen = Self.screenWhenReturningFromTool(phase: scanVM.phase)
    }

    static func screenWhenReturningFromTool(phase: ScanViewModel.Phase) -> Screen {
        phase == .done ? .summary : .scan
    }
}

enum PendingScan: Equatable {
    case standard
    case largeFiles(Int64)
}

enum ScanRequestDecision: Equatable {
    case start
    case needsConfirmation
}

enum ScanRequestGate {
    static func decision(hasSelection: Bool, isScanning: Bool) -> ScanRequestDecision {
        if hasSelection || isScanning {
            return .needsConfirmation
        }
        return .start
    }
}

enum ResultsDetailReuse {
    @MainActor
    static func viewModel(
        existing: ResultsViewModel?,
        make: () -> ResultsViewModel
    ) -> ResultsViewModel {
        if let existing { return existing }
        return make()
    }
}
