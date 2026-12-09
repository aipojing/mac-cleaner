import SwiftUI
import MacCleanerCore

struct ScanView: View {
    @Bindable var viewModel: ScanViewModel
    var onNavigate: ((String) -> Void)?
    var onRequestStandardScan: (() -> Void)?
    var onRequestLargeFileScan: ((Int64) -> Void)?
    @AppStorage(LargeFileThreshold.storageKey) private var largeFileMinimumSizeMB = LargeFileThreshold.default.rawValue
    @State private var showsLargeFileThresholdPicker = false

    var body: some View {
        HStack(spacing: 0) {
            leftPanel
            Divider()
            rightPanel
        }
    }

    // MARK: - 左侧：核心扫描入口

    private var leftPanel: some View {
        VStack(spacing: 0) {
            Spacer()

            if isScanning {
                scanningState
            } else if case let .failed(message) = viewModel.phase {
                failedState(message: message)
            } else {
                idleState
            }

            Spacer()
        }
        .frame(maxWidth: .infinity)
        .background(
            LinearGradient(
                colors: [Brand.accent.opacity(0.08), Color.clear],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
        )
    }

    private var idleState: some View {
        VStack(spacing: 20) {
            GradientIconBadge(icon: "sparkle.magnifyingglass", size: 88)

            VStack(spacing: 6) {
                Text("畅快清理，清爽一下")
                    .font(.title2)
                    .fontWeight(.bold)
                Text("欢迎使用 DevClean")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Button {
                if let onRequestStandardScan {
                    onRequestStandardScan()
                } else {
                    viewModel.startStandardScan()
                }
            } label: {
                Text("开始扫描")
                    .font(.title3)
                    .fontWeight(.semibold)
                    .frame(width: 160, height: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(Brand.accent)
            .controlSize(.large)
        }
    }

    private func failedState(message: String) -> some View {
        VStack(spacing: 20) {
            GradientIconBadge(icon: "exclamationmark.triangle", size: 88)

            VStack(spacing: 6) {
                Text("扫描未能完成")
                    .font(.title2)
                    .fontWeight(.bold)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
            }

            Button {
                viewModel.startScan()
            } label: {
                Text("重试")
                    .font(.title3)
                    .fontWeight(.semibold)
                    .frame(width: 160, height: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(Brand.accent)
            .controlSize(.large)
        }
        .padding(.horizontal, 32)
    }

    private var scanningState: some View {
        VStack(spacing: 24) {
            // 累计发现大小
            VStack(spacing: 8) {
                Text(SizeFormatter.format(bytes: viewModel.totalDiscoveredSize))
                    .font(.system(size: 40, weight: .bold, design: .rounded))
                    .foregroundStyle(Brand.accentGradient)
                    .contentTransition(.numericText())

                Text("已发现可清理")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            // 已完成模块列表
            VStack(alignment: .leading, spacing: 4) {
                ForEach(viewModel.completedModules, id: \.self) { moduleID in
                    if let result = viewModel.results.first(where: { $0.module == moduleID }) {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .font(.caption)
                            Text(moduleID.displayName)
                                .font(.caption)
                            Spacer()
                            Text(SizeFormatter.format(bytes: result.totalSize))
                                .font(.caption)
                                .fontWeight(.medium)
                        }
                    }
                }
            }
            .frame(width: 240)

            Spacer().frame(height: 4)

            // "正在扫描" + 取消按钮
            HStack {
                Text("正在扫描")
                    .font(.title2)
                    .fontWeight(.bold)
                Spacer()
                Button("取消") {
                    viewModel.cancel()
                }
                .controlSize(.small)
            }
            .frame(width: 320)

            // 当前扫描文件路径
            Text(shortScanPath)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 320, alignment: .leading)
                .animation(.none, value: shortScanPath)

            if viewModel.isScanStalled {
                Label(
                    "扫描在此处停留较久，可能在等待系统授权弹窗，请检查是否有被其他窗口遮挡的授权请求",
                    systemImage: "hand.raised"
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .frame(width: 320, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            }

            // 大文件实时候选预览（只读，扫描完成后才进入既有结果与清理流程）
            if viewModel.isLargeFileScan && !viewModel.liveLargeFileItems.isEmpty {
                liveLargeFilePreview
            }

            // 进度条
            if case let .scanning(completed, total) = viewModel.phase {
                ProgressView(value: Double(completed), total: Double(total))
                    .frame(width: 320)
                    .tint(Brand.accent)
            }
        }
    }

    /// 大文件扫描中的只读实时预览：最多 5 行，不含任何清理入口。
    private var liveLargeFilePreview: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("实时发现 · 扫描中")
                .font(.callout)
                .fontWeight(.semibold)
            Text("已发现 \(viewModel.liveLargeFileMatchCount) 个大文件，排名会持续更新")
                .font(.caption)
                .foregroundStyle(.secondary)

            ForEach(viewModel.liveLargeFileItems.prefix(5), id: \.path) { item in
                HStack(spacing: 6) {
                    Text(item.displayName)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text(SizeFormatter.format(bytes: item.allocatedSize))
                        .font(.caption)
                        .fontWeight(.medium)
                        .foregroundStyle(.secondary)
                }
            }

            Text("扫描完成后可查看全部结果并选择清理")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(12)
        .frame(width: 320, alignment: .leading)
        .background(
            Color(.controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .brandCard(cornerRadius: 12)
    }

    private var shortScanPath: String {
        let path = viewModel.currentScanPath
        guard !path.isEmpty else { return " " }
        let home = DiskScanner.homeDirectory
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    // MARK: - 右侧：工具卡片网格

    private var rightPanel: some View {
        VStack(spacing: 0) {
            LazyVGrid(columns: [
                GridItem(.flexible(), spacing: 16),
                GridItem(.flexible(), spacing: 16),
            ], spacing: 16) {
                ForEach(HomeToolCard.standard.prefix(2)) { card in
                    toolCard(card)
                }
                largeFilesToolCard
                ForEach(HomeToolCard.standard.dropFirst(2)) { card in
                    toolCard(card)
                }
            }
            .padding(24)

            Spacer()
        }
        .frame(maxWidth: .infinity)
        .background(Color(.windowBackgroundColor))
    }

    private var largeFilesToolCard: some View {
        Button {
            showsLargeFileThresholdPicker = true
        } label: {
            VStack(spacing: 10) {
                GradientIconBadge(icon: "doc.badge.gearshape", size: 56, colors: [.orange, .yellow])

                Text("大文件清理")
                    .font(.callout)
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)

                Text("查找 \(selectedLargeFileThreshold.displayName) 以上的文件")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 20)
            .brandCard()
        }
        .buttonStyle(BrandCardButtonStyle())
        .popover(isPresented: $showsLargeFileThresholdPicker, arrowEdge: .bottom) {
            largeFileThresholdPicker
        }
    }

    private var largeFileThresholdPicker: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("选择大文件阈值")
                .font(.headline)
            Text("阈值越高，候选越少，扫描通常更快。")
                .font(.caption)
                .foregroundStyle(.secondary)

            ForEach(LargeFileThreshold.allCases) { threshold in
                Button {
                    largeFileMinimumSizeMB = threshold.rawValue
                    showsLargeFileThresholdPicker = false
                    if let onRequestLargeFileScan {
                        onRequestLargeFileScan(threshold.minimumAllocatedSize)
                    } else {
                        startLargeFileScan(with: threshold)
                    }
                } label: {
                    HStack {
                        Text("扫描 \(threshold.displayName) 以上的文件")
                        Spacer()
                        if threshold == selectedLargeFileThreshold {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                .buttonStyle(.bordered)
            }

            HStack {
                Spacer()
                Button("取消") {
                    showsLargeFileThresholdPicker = false
                }
            }
        }
        .padding(16)
        .frame(width: 280)
    }

    private func toolCard(_ card: HomeToolCard) -> some View {
        Button {
            onNavigate?(card.destination.rawValue)
        } label: {
            VStack(spacing: 10) {
                GradientIconBadge(icon: card.icon, size: 56, colors: card.colors)

                Text(card.title)
                    .font(.callout)
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)

                Text(card.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 20)
            .brandCard()
        }
        .buttonStyle(BrandCardButtonStyle())
    }

    private var selectedLargeFileThreshold: LargeFileThreshold {
        LargeFileThreshold(rawValue: largeFileMinimumSizeMB) ?? .default
    }

    private func startLargeFileScan(with threshold: LargeFileThreshold) {
        viewModel.startLargeFileScan(minimumAllocatedSize: threshold.minimumAllocatedSize)
    }

    private var isScanning: Bool {
        if case .scanning = viewModel.phase { return true }
        return false
    }
}
