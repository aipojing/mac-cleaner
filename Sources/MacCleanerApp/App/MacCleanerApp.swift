import SwiftUI

/// 应用级入口：创建菜单栏模型并立即开始磁盘监控与定时扫描。
/// 弹窗的 `onAppear` 仍会调用 `start()`，该方法本身幂等。
@MainActor
struct ApplicationLaunch {
    let menuBarViewModel: MenuBarViewModel

    init(menuBarViewModel: MenuBarViewModel) {
        self.menuBarViewModel = menuBarViewModel
        menuBarViewModel.start()
    }
}

@main
struct MacCleanerApp: App {
    @State private var environment = AppEnvironment.production()
    @State private var menuBarVM = MenuBarViewModel()
    @State private var themeManager = ThemeManager.shared
    @State private var languageManager = LanguageManager.shared
    @State private var scanAction: () -> Void = {}
    @State private var newScanDisabled = false
    @State private var scheduledResults = ScheduledResultHandoff()

    var body: some Scene {
        Window("DevClean", id: "main") {
            ContentView(
                onScanRequested: $scanAction,
                newScanDisabled: $newScanDisabled,
                environment: environment,
                scheduledResults: scheduledResults
            )
                .background(MainWindowTagger())
                .tint(themeManager.accentColor)
                .environment(\.locale, languageManager.effectiveLocale)
                .task {
                    menuBarVM.onShowCachedResults = { results in
                        scheduledResults.present(results)
                    }
                    menuBarVM.onPromptRescan = { scheduledResults.promptRescan = true }
                    _ = ApplicationLaunch(menuBarViewModel: menuBarVM)
                }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 900, height: 600)
        .commands {
            AppCommands(scanAction: $scanAction, newScanDisabled: $newScanDisabled)
        }

        Settings {
            SettingsView(themeManager: themeManager, languageManager: languageManager, environment: environment)
                .environment(\.locale, languageManager.effectiveLocale)
        }

        MenuBarExtra {
            MenuBarPopoverView(viewModel: menuBarVM)
        } label: {
            Label(menuBarVM.menuBarLabel, systemImage: "internaldrive")
        }
        .menuBarExtraStyle(.window)
    }
}
