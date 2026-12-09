import Foundation

enum SettingsTab: String {
    case appearance
    case language
    case projectRoots
    case exclusions
    case scheduledScan
    case ai
}

struct SettingsWindowSize: Equatable {
    var width: Double
    var height: Double

    /// AI 页内容按 900 宽设计，其余标签保持原来的设置窗口。
    static func size(for tab: SettingsTab) -> SettingsWindowSize {
        switch tab {
        case .ai:
            return SettingsWindowSize(width: 900, height: 680)
        case .appearance, .language, .projectRoots, .exclusions, .scheduledScan:
            return SettingsWindowSize(width: 420, height: 420)
        }
    }
}

enum SettingsNavigation {
    static let selectedTabStorageKey = "settingsSelectedTab"

    static func selectedTab(in defaults: UserDefaults = .standard) -> SettingsTab {
        guard let rawValue = defaults.string(forKey: selectedTabStorageKey),
              let tab = SettingsTab(rawValue: rawValue) else {
            return .appearance
        }
        return tab
    }

    static func selectAI(in defaults: UserDefaults = .standard) {
        defaults.set(SettingsTab.ai.rawValue, forKey: selectedTabStorageKey)
    }
}
