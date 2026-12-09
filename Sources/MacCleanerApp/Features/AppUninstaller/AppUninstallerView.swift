import SwiftUI
import AppKit
import MacCleanerCore
import UniformTypeIdentifiers

struct UninstallFailurePresentation: Identifiable {
    let id: String
    let scope: String
    let path: String
    let error: String
    let reason: FailureReason
    let recoveryPath: String?
}

extension UninstallReport {
    var failurePresentations: [UninstallFailurePresentation] {
        var result: [UninstallFailurePresentation] = []
        if let appFailure {
            result.append(UninstallFailurePresentation(
                id: "app:\(appFailure.path)",
                scope: "应用本体",
                path: appFailure.path,
                error: appFailure.error,
                reason: appFailure.reason,
                recoveryPath: appFailure.recoveryPath
            ))
        }
        result.append(contentsOf: residualFailures.enumerated().map { index, failure in
            UninstallFailurePresentation(
                id: "residual:\(index):\(failure.path)",
                scope: "残留项",
                path: failure.path,
                error: failure.error,
                reason: failure.reason,
                recoveryPath: failure.recoveryPath
            )
        })
        return result
    }
}

struct AppUninstallerView: View {
    @Bindable var viewModel: AppUninstallerViewModel
    let onBack: () -> Void

    @State private var showConfirm = false
    @State private var pendingUninstallMode: UninstallMode = .application

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            if viewModel.phase == .loadingApps && viewModel.apps.isEmpty {
                loadingState
            } else {
                HStack(spacing: 0) {
                    appList
                    Divider()
                    detailPanel
                }
            }
        }
        .onAppear { viewModel.loadApps() }
        .onDisappear { viewModel.endSession() }
        .sheet(isPresented: .init(
            get: { viewModel.report != nil },
            set: { if !$0 { viewModel.report = nil } }
        )) {
            if let report = viewModel.report {
                uninstallCompletion(report)
            }
        }
    }

    private func uninstallCompletion(_ report: UninstallReport) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: report.failures == 0
                      ? "checkmark.circle.fill"
                      : "exclamationmark.triangle.fill")
                    .font(.title)
                    .foregroundStyle(report.failures == 0 ? .green : .orange)
                Text(report.completionTitle)
                    .font(.title2)
                    .fontWeight(.semibold)
                Spacer()
            }

            if report.appRemoved || report.residualsRemoved > 0 {
                Text("已移入废纸篓 \(SizeFormatter.format(bytes: report.bytesMovedToTrash))")
                    .font(.headline)
                Text("清空废纸篓后空间才会真正释放")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Text("应用本体 \(report.appRemoved ? "成功" : "未移除") · 残留成功 \(report.residualsRemoved) 项 · 失败 \(report.failures) 项")
                .font(.callout)

            let failures = report.failurePresentations
            if !failures.isEmpty {
                Divider()
                Text("失败详情")
                    .font(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(failures) { failure in
                            uninstallFailureRow(failure)
                        }
                    }
                }
                .frame(maxHeight: 260)
            }

            HStack {
                Spacer()
                Button("好") { viewModel.report = nil }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    private func uninstallFailureRow(_ failure: UninstallFailurePresentation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: CleanupFailurePresentation.icon(for: failure.reason))
                    .foregroundStyle(.red)
                Text(failure.scope)
                    .fontWeight(.semibold)
                Text(failure.reason.localizedDescription)
                    .foregroundStyle(.secondary)
            }
            Text(failure.path)
                .font(.caption)
                .textSelection(.enabled)
            Text(failure.error)
                .font(.caption2)
                .foregroundStyle(.secondary)
            if let recoveryPath = failure.recoveryPath {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("需要恢复: \(recoveryPath)")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                    Spacer()
                    Button("在 Finder 中显示") {
                        revealInFinder(recoveryPath)
                    }
                    .buttonStyle(.link)
                }
            }
        }
        .padding(10)
        .background(.gray.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }

    private func revealInFinder(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    /// 应用列表加载中：全区域居中提示
    private var loadingState: some View {
        VStack(spacing: 14) {
            Spacer()
            ProgressView()
                .controlSize(.large)
            Text("正在加载应用列表…")
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 16) {
            Button { onBack() } label: {
                Image(systemName: "chevron.backward")
            }
            .buttonStyle(.plain)
            .disabled(viewModel.isUninstalling)

            Image(systemName: "trash")
                .foregroundStyle(.red)
            Text("应用卸载器")
                .font(.headline)

            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
    }

    // MARK: - 左侧应用列表

    private var appList: some View {
        VStack(spacing: 0) {
            // 搜索框
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索应用...", text: $viewModel.searchText)
                    .textFieldStyle(.plain)
                    .disabled(viewModel.isUninstalling)
            }
            .padding(8)
            .background(.bar)

            Picker("排序", selection: $viewModel.sortMode) {
                ForEach(AppUninstallerViewModel.AppListSortMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .padding(.horizontal, 8)
            .padding(.bottom, 6)
            .background(.bar)
            .help("按名称或按应用及其关联资源的总大小排序")

            Divider()

            if let progressText = viewModel.associationProgressText {
                Text(progressText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                Divider()
            }

            if viewModel.isApplicationListUnavailable {
                VStack(spacing: 8) {
                    Text("未能读取应用列表")
                        .font(.callout)
                    Text("扫描被中断或没有找到应用")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("重新扫描") { viewModel.refreshApps() }
                        .controlSize(.small)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            }

            if let message = viewModel.unrecognizedDropMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            }

            List(viewModel.filteredApps, selection: appListSelection) { app in
                appRow(app)
                    .tag(app.id)
            }
            .listStyle(.inset)
            .disabled(viewModel.isUninstalling)
            .onDrop(of: [UTType.fileURL], isTargeted: nil) { providers in
                guard !viewModel.isUninstalling else { return false }
                handleDrop(providers)
                return true
            }
        }
        .frame(width: 280)
    }

    private var appListSelection: Binding<InstalledApp.ID?> {
        Binding(
            get: { viewModel.selectedApp?.id },
            set: { id in
                guard let id,
                      let app = viewModel.apps.first(where: { $0.id == id })
                else { return }
                viewModel.selectApp(app)
            }
        )
    }

    private func appRow(_ app: InstalledApp) -> some View {
        HStack(spacing: 10) {
            Image(nsImage: viewModel.cachedIcon(for: app))
                .resizable()
                .frame(width: 32, height: 32)

            VStack(alignment: .leading, spacing: 1) {
                Text(app.name)
                    .fontWeight(.medium)
                    .lineLimit(1)
                Text(appListSizeText(for: app))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()
        }
        .padding(.vertical, 2)
    }

    private func handleDrop(_ providers: [NSItemProvider]) {
        for provider in providers {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { item, _ in
                guard let data = item as? Data,
                      let url = URL(dataRepresentation: data, relativeTo: nil)
                else { return }
                Task { @MainActor in
                    viewModel.selectAppFromURL(url)
                }
            }
        }
    }

    // MARK: - 右侧详情

    private var detailPanel: some View {
        Group {
            if let app = viewModel.selectedApp {
                VStack(spacing: 0) {
                    appDetailHeader(app)
                    Divider()

                    if let residuals = viewModel.residuals {
                        residualsList(residuals)
                        Divider()
                        uninstallBar(app)
                    } else if viewModel.phase == .loadingApps {
                        VStack(spacing: 14) {
                            Spacer()
                            ProgressView()
                                .controlSize(.large)
                            Text("正在扫描应用关联资源…")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Text("完成后会自动显示这个应用的关联文件")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                            Spacer()
                        }
                    }
                }
            } else {
                VStack {
                    Spacer()
                    Image(systemName: "arrow.left.circle")
                        .font(.system(size: 48))
                        .foregroundStyle(.quaternary)
                    Text("选择一个应用查看详情")
                        .foregroundStyle(.secondary)
                    Text("也可以拖放 .app 文件到左侧列表")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func appDetailHeader(_ app: InstalledApp) -> some View {
        HStack(spacing: 12) {
            Image(nsImage: viewModel.cachedIcon(for: app))
                .resizable()
                .frame(width: 48, height: 48)

            VStack(alignment: .leading, spacing: 2) {
                Text(app.name).font(.title3).fontWeight(.semibold)
                Text(app.bundleID).font(.caption).foregroundStyle(.secondary)
                Text(appDetailSizeText(for: app))
                    .font(.caption).foregroundStyle(.secondary)
            }

            Spacer()
        }
        .padding(16)
    }

    private func residualsList(_ residuals: AppResidualFiles) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                residualsSummaryHeader
                    .padding(.vertical, 8)

                Divider()

                ForEach(residuals.groups) { group in
                    residualGroupHeader(group)
                        .padding(.top, 12)
                        .padding(.bottom, 4)

                    ForEach(group.items) { item in
                        residualRow(item)
                        Divider().padding(.leading, checkboxMetrics.contentLeading)
                    }
                }
            }
        }
    }

    /// 关联文件列表的勾选列：全选、分组全选与条目行共用，保证同列对齐。
    private var checkboxMetrics: SelectionCheckboxMetrics { .residualList }

    private var residualsSummaryHeader: some View {
        HStack(spacing: checkboxMetrics.spacing) {
            SelectionCheckbox(
                state: viewModel.selectAllScopeSelectionState,
                isEnabled: viewModel.hasSelectAllScopeResiduals && !viewModel.isUninstalling,
                metrics: checkboxMetrics,
                accessibilityLabel: "全选",
                help: "勾选全部可删除的关联文件；与其他应用共用的条目不会被勾选"
            ) {
                viewModel.toggleSelectAllScopeResiduals()
            }

            Text("全选")
                .font(.callout)
                .fontWeight(.medium)

            Text("\(viewModel.selectedSelectableResidualCount)/\(viewModel.selectableResidualCount) 项已选 · 专属可批量 \(viewModel.bulkSelectableResidualCount) 项")
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer()

            Button(viewModel.bulkSelectionActionTitle) {
                viewModel.toggleBulkSelectableResiduals()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!viewModel.hasBulkSelectableResiduals || viewModel.isUninstalling)
        }
        .padding(.leading, checkboxMetrics.leadingInset)
        .padding(.trailing, 16)
    }

    private func residualGroupHeader(_ group: ResidualGroup) -> some View {
        HStack(spacing: checkboxMetrics.spacing) {
            SelectionCheckbox(
                state: viewModel.selectAllScopeSelectionState(in: group),
                isEnabled: viewModel.hasSelectAllScopeResiduals(in: group) && !viewModel.isUninstalling,
                metrics: checkboxMetrics,
                accessibilityLabel: "全选本组",
                help: "勾选本组全部可删除的关联文件；与其他应用共用的条目不会被勾选"
            ) {
                viewModel.toggleSelectAllScopeResiduals(in: group)
            }

            HStack {
                Text(group.label)
                Spacer()
                Text("\(group.items.count) 项 · \(SizeFormatter.format(bytes: group.totalSize))")
            }
            .font(.caption)
            .fontWeight(.semibold)
            .foregroundStyle(.secondary)
        }
        .padding(.leading, checkboxMetrics.leadingInset)
        .padding(.trailing, 16)
    }

    private func residualRow(_ item: ResidualItem) -> some View {
        let selectable = viewModel.canSelect(item)
        return HStack(spacing: checkboxMetrics.spacing) {
            Button {
                viewModel.toggleResidual(item)
            } label: {
                Image(systemName: selectable
                    ? (viewModel.isResidualSelected(item) ? "checkmark.circle.fill" : "circle")
                    : "minus.circle")
                    .foregroundStyle(selectable
                        ? (viewModel.isResidualSelected(item) ? Color.blue : Color.secondary)
                        : Color.secondary.opacity(0.4))
                    .selectionCheckboxColumn(checkboxMetrics)
            }
            .buttonStyle(.plain)
            .disabled(!selectable || viewModel.isUninstalling)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(item.name).fontWeight(.medium).lineLimit(1)
                    Text(item.ownershipPresentation.label)
                        .font(.caption2)
                        .foregroundStyle(ownershipColor(item.ownershipPresentation))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            ownershipColor(item.ownershipPresentation).opacity(0.12),
                            in: Capsule()
                        )
                }
                Text(shortPath(item.path))
                    .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                if let evidence = item.evidenceSummary {
                    Text(evidence)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .help(evidence)
                }
                if item.fileIdentity == nil {
                    Text("无法验证文件身份，已跳过")
                        .font(.caption2).foregroundStyle(.orange)
                }
            }

            Spacer()

            Text(SizeFormatter.format(bytes: item.size))
                .font(.callout).monospacedDigit().foregroundStyle(.secondary)

            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
            } label: {
                Image(systemName: "folder").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, checkboxMetrics.leadingInset)
        .padding(.trailing, 16)
        .padding(.vertical, 4)
    }

    private func uninstallBar(_ app: InstalledApp) -> some View {
        let summary = viewModel.uninstallSelectionSummary
        let runningConfirmation = UninstallConfirmation.make(
            appName: app.name,
            isRunning: viewModel.selectedAppIsRunning
        )
        let bar = HStack {
            Text(summary.footer)
                .font(.callout).foregroundStyle(.secondary)
            Spacer()
            Button("仅清理关联文件") {
                pendingUninstallMode = .residualsOnly
                showConfirm = true
            }
            .disabled(viewModel.isUninstalling || summary.residualCount == 0)
            Button(role: .destructive) {
                pendingUninstallMode = .application
                viewModel.refreshRunningState()
                showConfirm = true
            } label: {
                if viewModel.isUninstalling {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("正在卸载…")
                    }
                } else {
                    Text(summary.primaryButtonTitle)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(viewModel.isUninstalling)
            .confirmationDialog(
                pendingUninstallMode == .residualsOnly ? "确认清理关联文件" : runningConfirmation.title,
                isPresented: $showConfirm
            ) {
                Button(confirmTitle(summary: summary, running: runningConfirmation), role: .destructive) {
                    showConfirm = false
                    if pendingUninstallMode == .residualsOnly {
                        viewModel.uninstall(mode: .residualsOnly)
                    } else if runningConfirmation.offersQuit {
                        viewModel.quitAndUninstall()
                    } else {
                        viewModel.uninstall()
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text(confirmMessage(summary: summary, running: runningConfirmation))
            }
            if let message = viewModel.uninstallBlockedMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(16)
        .background(.bar)
        return bar
    }

    private func confirmTitle(
        summary: UninstallSelectionSummary,
        running: UninstallConfirmation
    ) -> String {
        if pendingUninstallMode == .residualsOnly { return "仅清理关联文件" }
        if running.offersQuit { return running.confirmTitle }
        return summary.residualCount == 0 ? "仅卸载应用" : "卸载并清理残留"
    }

    private func confirmMessage(
        summary: UninstallSelectionSummary,
        running: UninstallConfirmation
    ) -> String {
        if pendingUninstallMode == .residualsOnly { return summary.residualsOnlyMessage }
        if running.offersQuit { return running.message }
        return summary.confirmationMessage
    }

    private func shortPath(_ path: String) -> String {
        let home = DiskScanner.homeDirectory
        if path.hasPrefix(home) { return "~" + path.dropFirst(home.count) }
        return path
    }

    private func ownershipColor(_ presentation: ResidualOwnershipPresentation) -> Color {
        switch presentation {
        case .exclusive: .green
        case .shared: .orange
        case .heuristic: .yellow
        case .unknown: .gray
        }
    }

    private func appListSizeText(for app: InstalledApp) -> String {
        if viewModel.hasScannedResidualTotal(for: app) {
            return "总计 \(SizeFormatter.format(bytes: viewModel.displaySize(for: app)))"
        }
        return "应用 \(SizeFormatter.format(bytes: app.bundleSize))"
    }

    private func appDetailSizeText(for app: InstalledApp) -> String {
        guard viewModel.hasScannedResidualTotal(for: app), let residuals = viewModel.residuals else {
            return "版本 \(app.version)  应用大小 \(SizeFormatter.format(bytes: app.bundleSize))"
        }
        return "版本 \(app.version)  应用 \(SizeFormatter.format(bytes: app.bundleSize)) · 残留 \(SizeFormatter.format(bytes: residuals.totalSize)) · 总计 \(SizeFormatter.format(bytes: viewModel.displaySize(for: app)))"
    }
}
