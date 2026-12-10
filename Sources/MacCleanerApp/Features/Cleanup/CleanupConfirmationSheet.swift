import SwiftUI
import MacCleanerCore

/// 清理前的清单面板：按永久删除和移入废纸篓分组，受限条目单独高亮。
struct CleanupConfirmationSheet: View {
    let items: [CleanableItem]
    let allKnownItems: [CleanableItem]
    let onConfirm: () -> Void
    let onPreview: () -> Void
    let onCancel: () -> Void

    @State private var acknowledged = false

    private var model: CleanupConfirmation {
        CleanupConfirmation(items: items, allKnownItems: allKnownItems)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("确认清理")
                .font(.title2)
                .fontWeight(.bold)
            sectionList(model.permanent)
            sectionList(model.trash)
            if model.requiresAcknowledgement {
                Toggle("我了解这些内容无法恢复", isOn: $acknowledged)
            }
            HStack {
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("预览") { onPreview() }
                Button("开始清理") { onConfirm() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canConfirm(acknowledged: acknowledged))
            }
        }
        .padding(20)
        .frame(minWidth: 520, minHeight: 420)
    }

    private func sectionList(_ section: CleanupConfirmation.Section) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(section.disposition.title) · \(section.count) 项 · \(SizeFormatter.format(bytes: section.totalBytes))")
                .font(.headline)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(section.items) { item in
                        row(item, in: section)
                    }
                }
            }
            .frame(maxHeight: 140)
        }
    }

    private func row(_ item: CleanableItem, in section: CleanupConfirmation.Section) -> some View {
        HStack {
            Text(item.displayName)
            Spacer()
            Text(SizeFormatter.format(bytes: item.allocatedSize))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(section.isRestricted(item) ? Color.orange.opacity(0.18) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}
