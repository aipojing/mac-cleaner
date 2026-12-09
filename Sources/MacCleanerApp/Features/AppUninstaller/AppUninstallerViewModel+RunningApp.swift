import AppKit
import Foundation
import MacCleanerCore

struct WorkspaceRunningApplicationQuery: RunningApplicationQuerying {
    func isRunning(bundlePath: String) -> Bool {
        !applications(at: bundlePath).isEmpty
    }

    func requestQuit(bundlePath: String) {
        for application in applications(at: bundlePath) {
            application.terminate()
        }
    }

    private func applications(at bundlePath: String) -> [NSRunningApplication] {
        let path = URL(fileURLWithPath: bundlePath).standardizedFileURL.path
        return NSWorkspace.shared.runningApplications.filter { application in
            application.bundleURL?.standardizedFileURL.path == path
        }
    }
}

struct UninstallConfirmation: Equatable {
    let title: String
    let message: String
    let confirmTitle: String
    let offersQuit: Bool

    static func make(appName: String, isRunning: Bool) -> UninstallConfirmation {
        if isRunning {
            return UninstallConfirmation(
                title: "应用正在运行，请先退出",
                message: "\(appName) 正在运行。退出后再卸载，仍未退出则中止。",
                confirmTitle: "退出并卸载",
                offersQuit: true
            )
        }
        return UninstallConfirmation(
            title: "确认卸载",
            message: "将移除 \(appName) 及选中的残留文件到废纸篓\n可从废纸篓恢复",
            confirmTitle: "卸载并清理残留",
            offersQuit: false
        )
    }
}

struct RunningApplicationQuitGate: Sendable {
    var timeout: Duration = .seconds(5)
    var poll: Duration = .milliseconds(200)

    func didQuit(
        isRunning: @Sendable () -> Bool,
        requestQuit: @Sendable () -> Void,
        sleep: @Sendable (Duration) async -> Void = { duration in
            try? await Task.sleep(for: duration)
        },
        now: @Sendable () -> ContinuousClock.Instant = { .now }
    ) async -> Bool {
        requestQuit()
        let start = now()
        while isRunning() {
            if now() - start >= timeout { return false }
            await sleep(poll)
        }
        return true
    }
}

extension AppUninstallerViewModel {
    func refreshRunningState() {
        guard let path = selectedApp?.path else {
            selectedAppIsRunning = false
            return
        }
        selectedAppIsRunning = runningApplications.isRunning(bundlePath: path)
    }

    func quitAndUninstall() {
        guard let path = selectedApp?.path else { return }
        let query = runningApplications
        uninstallBlockedMessage = nil
        Task {
            let quit = await RunningApplicationQuitGate().didQuit(
                isRunning: { query.isRunning(bundlePath: path) },
                requestQuit: { query.requestQuit(bundlePath: path) }
            )
            if quit {
                uninstall()
            } else {
                uninstallBlockedMessage = "应用仍在运行，已中止卸载"
            }
        }
    }
}
