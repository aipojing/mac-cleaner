import SwiftUI
import MacCleanerCore

struct ItemRowView: View {
    let item: CleanableItem
    let isSelected: Bool
    let onToggle: () -> Void
    let assessmentState: AIAssessmentState?
    let isPartOfBatchAnalysis: Bool
    /// 本地可执行性预判：false 时即使 AI 建议操作也无法执行
    let isLocallyExecutable: Bool
    let onAnalyze: () -> Void
    let onReanalyze: () -> Void
    let onCancelAnalysis: () -> Void
    /// 已被选中的父条目包含：显示“已包含”并禁用勾选。
    var isIncludedByParent: Bool = false
    /// 大文件受保护子树（~/.colima 等）：禁用勾选并显示一行说明。
    var protectedZone: LargeFileProtectedZone? = nil
    /// 只作说明的条目（容器数据卷、未运行的运行时等）：禁用勾选。
    var isInformational: Bool = false

    @State private var showAI = false

    private var isToggleDisabled: Bool {
        isIncludedByParent || protectedZone != nil || isInformational || !isLocallyExecutable
    }

    /// 不可执行的说明与有没有 AI 结论无关。
    static func notExecutableExplanation(isLocallyExecutable: Bool, hasAssessment: Bool) -> String? {
        guard !isLocallyExecutable else { return nil }
        _ = hasAssessment
        return "本地安全校验未通过，无法执行"
    }

    private var checkboxSymbol: String {
        if protectedZone != nil { return "lock.circle" }
        if isInformational { return "info.circle" }
        if isIncludedByParent { return "checkmark.circle" }
        return isSelected ? "checkmark.circle.fill" : "circle"
    }

    private var checkboxHelp: Text {
        if protectedZone != nil { return Text("该位置由专门模块管理，大文件模块不会删除") }
        if isInformational { return Text("该条目仅供说明，不提供清理") }
        return isIncludedByParent ? Text("已由选中的父条目包含，清理时只删除父目录一次") : Text("")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: SelectionCheckboxMetrics.resultsList.spacing) {
                Button(action: onToggle) {
                    Image(systemName: checkboxSymbol)
                        .foregroundStyle(isSelected && !isToggleDisabled ? .blue : .secondary)
                        .selectionCheckboxColumn(.resultsList)
                }
                .buttonStyle(.plain)
                .disabled(isToggleDisabled)
                .help(checkboxHelp)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(item.displayName)
                            .fontWeight(.medium)
                            .lineLimit(1)
                        if isIncludedByParent {
                            Text("已包含")
                                .font(.caption2)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(.quaternary, in: Capsule())
                                .foregroundStyle(.secondary)
                        }
                    }

                    Text(displayPath)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(item.path)

                    if let zone = protectedZone {
                        Text("属于\(zone.contentDescription)，请在「\(zone.ownerModule.displayName)」模块中回收空间")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                    }
                }

                Spacer()

                aiActionView

                SizeLabel(bytes: item.size)
                    .frame(minWidth: 70, alignment: .trailing)

                // 容器运行时等条目的路径是虚拟标识，磁盘上没有对应位置；保留占位以对齐列。
                Button {
                    revealInFinder()
                } label: {
                    Image(systemName: "folder")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("在 Finder 中显示")
                .opacity(Self.canReveal(path: item.path) ? 1 : 0)
                .disabled(!Self.canReveal(path: item.path))
                .accessibilityHidden(!Self.canReveal(path: item.path))
            }
            .contentShape(Rectangle())
            .onTapGesture {
                guard !isToggleDisabled else { return }
                onToggle()
            }

            if let message = Self.notExecutableExplanation(
                isLocallyExecutable: isLocallyExecutable,
                hasAssessment: assessmentState?.assessment != nil
            ) {
                Label(message, systemImage: "lock.shield")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.leading, 40)
            }
            if let assessment = assessmentState?.assessment {
                AIAssessmentCard(
                    assessment: assessment,
                    fromCache: isCachedState
                )
                .padding(.leading, 40)
            }
            if case let .failed(message, _) = assessmentState {
                HStack(spacing: 8) {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                    Button("重试") { onAnalyze() }
                        .font(.caption)
                        .buttonStyle(.plain)
                        .foregroundStyle(.blue)
                }
                .padding(.leading, 40)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - AI 状态操作区（不含选择控件）

    @ViewBuilder
    private var aiActionView: some View {
        switch assessmentState {
        case .notConfigured:
            Text("未配置 API Key")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .loading:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                if isPartOfBatchAnalysis {
                    Text("批量分析中")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Button("取消") { onCancelAnalysis() }
                        .font(.caption)
                        .buttonStyle(.plain)
                        .foregroundStyle(.blue)
                }
            }
        case .cached, .fresh:
            Button("AI 重新检查") { onReanalyze() }
                .font(.caption)
                .buttonStyle(.plain)
                .foregroundStyle(.blue)
        case let .failed(_, previous):
            if previous != nil {
                Button("AI 重新检查") { onReanalyze() }
                    .font(.caption)
                    .buttonStyle(.plain)
                    .foregroundStyle(.blue)
            } else {
                Button("AI 分析") { onAnalyze() }
                    .font(.caption)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        case .notAnalyzed, .none:
            Button("AI 分析") { onAnalyze() }
                .font(.caption)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
    }

    private var isCachedState: Bool {
        if case .cached = assessmentState { return true }
        return false
    }

    private var displayPath: String {
        let home = DiskScanner.homeDirectory
        if item.path.hasPrefix(home) {
            return "~" + item.path.dropFirst(home.count)
        }
        return item.path
    }

    /// 只有文件系统绝对路径才能在访达中定位。
    static func canReveal(path: String) -> Bool {
        path.hasPrefix("/")
    }

    private func revealInFinder() {
        let url = URL(fileURLWithPath: item.path)
        if FileManager.default.fileExists(atPath: item.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            let parent = url.deletingLastPathComponent()
            NSWorkspace.shared.open(parent)
        }
    }
}
