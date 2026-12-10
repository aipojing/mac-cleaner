import SwiftUI
import MacCleanerCore

/// 排除规则设置。四种规则都可以新增，损坏的规则文件可以重置为空。
struct ExclusionRulesSettingsView: View {
    @State private var model: ExclusionRulesViewModel
    @State private var draftType: ExclusionType = .permanentKeep
    @State private var draftLabel = ""
    @State private var draftPattern = ""
    @State private var draftDays = 7
    @State private var draftBytes = 1024
    @State private var formError: String?

    init(manager: ExclusionManager = .shared) {
        _model = State(initialValue: ExclusionRulesViewModel(manager: manager))
    }

    var body: some View {
        Form {
            if let message = model.unavailableMessage {
                Section("规则文件不可用") {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Button("重置为空规则") {
                        Task { try? await model.resetToEmpty() }
                    }
                }
            } else {
                Section("已有规则") {
                    if model.rules.isEmpty {
                        Text("还没有排除规则")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(model.rules) { rule in
                            ruleRow(rule)
                        }
                    }
                }
                Section("新增规则") {
                    Picker("类型", selection: $draftType) {
                        Text("路径通配").tag(ExclusionType.pathPattern)
                        Text("最近 N 天").tag(ExclusionType.recency)
                        Text("最小大小").tag(ExclusionType.minSize)
                        Text("永久保留").tag(ExclusionType.permanentKeep)
                    }
                    TextField("说明", text: $draftLabel)
                    draftFields
                    if let formError {
                        Text(formError)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Button("添加规则") { Task { await addDraft() } }
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .task { await model.reload() }
    }

    @ViewBuilder
    private var draftFields: some View {
        switch draftType {
        case .pathPattern, .permanentKeep:
            TextField("路径", text: $draftPattern)
        case .recency:
            Stepper("最近 \(draftDays) 天", value: $draftDays, in: 1...3650)
        case .minSize:
            TextField("最小字节", value: $draftBytes, format: .number)
        }
    }

    private func ruleRow(_ rule: ExclusionRule) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(rule.label)
                Text(detail(for: rule))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("启用", isOn: Binding(
                get: { rule.enabled },
                set: { enabled in
                    Task { try? await model.setEnabled(enabled, id: rule.id) }
                }
            ))
            .labelsHidden()
            Button("删除") {
                Task { try? await model.delete(id: rule.id) }
            }
        }
    }

    private func detail(for rule: ExclusionRule) -> String {
        switch rule.type {
        case .pathPattern: return "路径通配 \(rule.pattern ?? "")"
        case .recency: return "最近 \(rule.days ?? 0) 天"
        case .minSize: return "小于 \(rule.minBytes ?? 0) 字节"
        case .permanentKeep: return "永久保留 \(rule.pattern ?? "")"
        }
    }

    private func addDraft() async {
        let label = draftLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else {
            formError = "请填写说明"
            return
        }
        let rule: ExclusionRule
        switch draftType {
        case .pathPattern:
            guard !draftPattern.isEmpty else {
                formError = "请填写路径"
                return
            }
            rule = .pathExclusion(pattern: draftPattern, label: label)
        case .recency:
            rule = .recencyExclusion(days: draftDays, label: label)
        case .minSize:
            rule = .minSizeExclusion(bytes: Int64(draftBytes), label: label)
        case .permanentKeep:
            guard !draftPattern.isEmpty else {
                formError = "请填写路径"
                return
            }
            rule = .permanentKeep(path: draftPattern, label: label)
        }
        do {
            try await model.add(rule)
            draftLabel = ""
            draftPattern = ""
            formError = nil
        } catch {
            formError = error.localizedDescription
        }
    }
}
