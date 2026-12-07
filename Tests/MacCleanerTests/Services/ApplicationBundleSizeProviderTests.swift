import Foundation
import Testing
@testable import MacCleanerCore

@Suite
struct ApplicationBundleSizeProviderTests {
    @Test("Spotlight 只接受正物理大小")
    func acceptsOnlyPositivePhysicalSize() {
        let appURL = URL(fileURLWithPath: "/tmp/Demo.app")

        let positive = SpotlightApplicationBundleSizeProvider { _ in NSNumber(value: 42_000) }
        let zero = SpotlightApplicationBundleSizeProvider { _ in NSNumber(value: 0) }
        let negative = SpotlightApplicationBundleSizeProvider { _ in NSNumber(value: -1) }
        let missing = SpotlightApplicationBundleSizeProvider { _ in nil }

        #expect(positive.physicalSize(at: appURL) == 42_000)
        #expect(zero.physicalSize(at: appURL) == nil)
        #expect(negative.physicalSize(at: appURL) == nil)
        #expect(missing.physicalSize(at: appURL) == nil)
    }
}
