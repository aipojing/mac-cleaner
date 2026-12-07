import Foundation
import Testing
import MacCleanerCore
@testable import DevClean

@MainActor
@Suite("App uninstaller list sorting")
struct AppUninstallerSortTests {
    private func app(_ name: String, size: Int64) -> InstalledApp {
        let path = "/Applications/\(name).app"
        return InstalledApp(
            catalogKey: ApplicationCatalogKey(bundleIdentifier: "com.example.\(name)", canonicalPath: path),
            name: name,
            executableName: name,
            bundleID: "com.example.\(name)",
            version: "1.0",
            path: path,
            bundleSize: size,
            iconPath: nil,
            vendorToken: "example",
            productToken: name,
            fileIdentity: nil
        )
    }

    @Test func nameModeKeepsScanOrderAndSizeModePutsLargestFirst() {
        let viewModel = AppUninstallerViewModel()
        viewModel.apps = [app("Alpha", size: 10), app("Beta", size: 300), app("Gamma", size: 10)]

        #expect(viewModel.filteredApps.map(\.name) == ["Alpha", "Beta", "Gamma"])
        viewModel.sortMode = .size
        #expect(viewModel.filteredApps.map(\.name) == ["Beta", "Alpha", "Gamma"])
    }

    @Test func sizeModeAppliesToSearchResults() {
        let viewModel = AppUninstallerViewModel()
        viewModel.apps = [app("Alpha", size: 10), app("Beta", size: 300), app("Alto", size: 50)]
        viewModel.sortMode = .size
        viewModel.searchText = "al"

        #expect(viewModel.filteredApps.map(\.name) == ["Alto", "Alpha"])
    }
}
