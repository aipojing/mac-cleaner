import Testing
@testable import MacCleanerCore

@Suite("Residual versioned product name")
struct ResidualVersionedProductNameTests {
    @Test func compactKeepsOnlyLettersAndDigits() {
        #expect(ResidualVersionedProductName.compact("IntelliJ IDEA") == "intellijidea")
        #expect(ResidualVersionedProductName.compact("Android-Studio 2") == "androidstudio2")
    }

    @Test(arguments: [
        ("IntelliJIdea2026.1", "intellijidea"),
        ("PyCharm2025.3", "pycharm"),
        ("AndroidStudio-2024.2", "androidstudio"),
        ("Sketch 101", "sketch"),
    ])
    func stripsTrailingVersion(name: String, expected: String) {
        #expect(ResidualVersionedProductName.compactStemWithoutVersion(name) == expected)
    }

    @Test(arguments: ["consentOptions", "Daemon", "2026.1", "bl2", "widget-helper", "v2.old"])
    func namesWithoutATrailingVersionOrWithTooLittleLeftAreIgnored(name: String) {
        #expect(ResidualVersionedProductName.compactStemWithoutVersion(name) == nil)
    }
}
