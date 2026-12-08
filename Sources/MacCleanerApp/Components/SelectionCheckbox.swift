import SwiftUI

/// 一组条目的勾选状态：全选控件据此显示空心圆 / 减号 / 对勾。
enum SelectionState: Equatable, Sendable {
    case none
    case partial
    case all

    /// 由“范围内已选数 / 范围总数”得出三态；范围为空视为未选。
    static func of(selected: Int, total: Int) -> SelectionState {
        guard total > 0, selected > 0 else { return .none }
        return selected >= total ? .all : .partial
    }

    var symbolName: String {
        switch self {
        case .none: "circle"
        case .partial: "minus.circle.fill"
        case .all: "checkmark.circle.fill"
        }
    }

    var accessibilityValue: String {
        switch self {
        case .none: "未选"
        case .partial: "部分已选"
        case .all: "已全选"
        }
    }
}

/// 勾选列的布局参数。同一列表的全选控件与条目行共用同一组参数，
/// 保证勾选圈处于同一列（相同的左侧内边距、宽度和字号）。
struct SelectionCheckboxMetrics: Sendable {
    let font: Font
    /// 勾选图标所占列宽（图标居中）。
    let width: CGFloat
    /// 勾选列距列表左边缘的距离。
    let leadingInset: CGFloat
    /// 勾选列与右侧内容的间距。
    let spacing: CGFloat

    /// 勾选列右侧内容的起点，供分隔线等缩进使用。
    var contentLeading: CGFloat { leadingInset + width + spacing }

    /// 应用卸载器“关联文件”列表。
    static let residualList = SelectionCheckboxMetrics(
        font: .body, width: 20, leadingInset: 16, spacing: 10
    )

    /// 扫描结果列表。
    static let resultsList = SelectionCheckboxMetrics(
        font: .title3, width: 24, leadingInset: 16, spacing: 12
    )
}

extension View {
    /// 把勾选图标放进统一的勾选列（字号 + 固定列宽）。
    func selectionCheckboxColumn(_ metrics: SelectionCheckboxMetrics) -> some View {
        font(metrics.font).frame(width: metrics.width, alignment: .center)
    }
}

/// 三态全选控件，外观与条目行的勾选圈一致。
struct SelectionCheckbox: View {
    let state: SelectionState
    let isEnabled: Bool
    let metrics: SelectionCheckboxMetrics
    let accessibilityLabel: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: state.symbolName)
                .foregroundStyle(iconColor)
                .selectionCheckboxColumn(metrics)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .help(help)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(isEnabled ? state.accessibilityValue : "不可用")
    }

    private var iconColor: Color {
        guard isEnabled else { return Color.secondary.opacity(0.4) }
        return state == .none ? Color.secondary : Color.blue
    }
}
