import Foundation

public protocol ApplicationBundleSizeProviding: Sendable {
    func physicalSize(at appURL: URL) -> Int64?
}

public struct SpotlightApplicationBundleSizeProvider: ApplicationBundleSizeProviding {
    private let metadataValue: @Sendable (URL) -> NSNumber?

    public init() {
        self.metadataValue = { appURL in
            guard let item = NSMetadataItem(url: appURL) else { return nil }
            return item.value(forAttribute: "kMDItemPhysicalSize") as? NSNumber
        }
    }

    init(metadataValue: @escaping @Sendable (URL) -> NSNumber?) {
        self.metadataValue = metadataValue
    }

    public func physicalSize(at appURL: URL) -> Int64? {
        guard let value = metadataValue(appURL), value.int64Value > 0 else {
            return nil
        }
        return value.int64Value
    }
}
