import SwiftUI
import MacCleanerCore

/// 定时扫描设置：开关、周期、低空间阈值和通知。
struct ScheduledScanSettingsView: View {
    @State private var enabled = false
    @State private var intervalSeconds = 86_400
    @State private var threshold = 10.0
    @State private var notify = true

    var body: some View {
        Form {
            Toggle("启用定时扫描", isOn: $enabled)
            Picker("周期", selection: $intervalSeconds) {
                Text("每小时").tag(3600)
                Text("每天").tag(86_400)
                Text("每周").tag(604_800)
            }
            Stepper(value: $threshold, in: 1...50, step: 1) {
                Text("低空间阈值 \(Int(threshold))%")
            }
            Toggle("空间不足时通知", isOn: $notify)
            Button("保存") { Task { await save() } }
        }
        .formStyle(.grouped)
        .padding()
        .task { await load() }
    }

    private func load() async {
        let config = await ScheduledScanService.shared.currentConfig
        enabled = config.enabled
        intervalSeconds = config.intervalSeconds
        threshold = config.lowSpaceThresholdPercent
        notify = config.notifyOnLowSpace
    }

    private func save() async {
        let current = await ScheduledScanService.shared.currentConfig
        await ScheduledScanService.shared.updateConfig(current.withSettings(
            enabled: enabled,
            intervalSeconds: intervalSeconds,
            lowSpaceThresholdPercent: threshold,
            notifyOnLowSpace: notify
        ))
    }
}
