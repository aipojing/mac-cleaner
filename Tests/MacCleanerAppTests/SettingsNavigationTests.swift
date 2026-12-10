import Foundation
import Testing
@testable import DevClean

@Suite("Settings navigation")
struct SettingsNavigationTests {
    @Test("菜单栏选择 AI 设置后保存 AI 标签")
    func selectsAITab() throws {
        let suiteName = "SettingsNavigationTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        SettingsNavigation.selectAI(in: defaults)

        #expect(SettingsNavigation.selectedTab(in: defaults) == .ai)
    }

    @Test("AI 标签使用按页面设计的窗口，其余标签保持 420×420")
    func windowSizeFollowsTab() {
        #expect(SettingsWindowSize.size(for: .ai) == SettingsWindowSize(width: 900, height: 680))
        let compact = SettingsWindowSize(width: 420, height: 420)
        #expect(SettingsWindowSize.size(for: .appearance) == compact)
        #expect(SettingsWindowSize.size(for: .language) == compact)
        #expect(SettingsWindowSize.size(for: .projectRoots) == compact)
        #expect(SettingsWindowSize.size(for: .exclusions) == compact)
        #expect(SettingsWindowSize.size(for: .scheduledScan) == compact)
    }
}
