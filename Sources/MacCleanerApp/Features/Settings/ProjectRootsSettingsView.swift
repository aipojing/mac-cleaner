import AppKit
import SwiftUI
import MacCleanerCore

/// 设置页“扫描目录”标签：项目构建产物模块的扫描根列表。
struct ProjectRootsSettingsView: View {
    @State private var viewModel = ProjectRootsSettingsViewModel()

    var body: some View {
        Form {
            Section("项目构建产物扫描目录") {
                if viewModel.usesHomeDirectory {
                    Text("未配置时扫描整个主目录")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(viewModel.roots, id: \.self) { root in
                        rootRow(root)
                    }
                }
                Button("添加目录…", action: chooseDirectories)
            }

            Section {
                Text("互相包含的目录只扫描最外层。系统目录与 ~/Library 不能作为扫描目录。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let message = viewModel.errorMessage {
                    Text("无法保存扫描目录：\(message)")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear { viewModel.reload() }
    }

    private func rootRow(_ root: String) -> some View {
        let issue = viewModel.invalidRoots.first { $0.path == root }
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(root)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(root)
                if let issue {
                    Text("扫描时会被忽略：\(issue.message)")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
            Button(role: .destructive) {
                viewModel.remove(root)
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.plain)
            .help("移除")
        }
    }

    private func chooseDirectories() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.message = String(localized: "选择要扫描项目构建产物的目录")
        guard panel.runModal() == .OK else { return }
        viewModel.add(panel.urls.map(\.path))
    }
}
