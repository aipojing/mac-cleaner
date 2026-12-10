import Foundation

/// 可用空间百分比是否低于配置的阈值。
public enum LowSpacePolicy {
    public static func isLow(freePercent: Double, thresholdPercent: Double) -> Bool {
        freePercent < thresholdPercent
    }
}

/// 同一次低空间只通知一次。恢复到阈值以上之后，再次跌破才通知下一次。
public struct LowSpaceEpisode: Sendable {
    public private(set) var isInEpisode = false

    public init() {}

    /// 返回这一次观察是否应该发出通知。
    public mutating func observe(isLow: Bool) -> Bool {
        if isLow {
            if isInEpisode { return false }
            isInEpisode = true
            return true
        }
        isInEpisode = false
        return false
    }
}

/// 后台扫描结果是否还能直接打开。超过 24 小时就要提示并重扫。
public enum CachedScanFreshness: Equatable, Sendable {
    public static let maximumAge: TimeInterval = 24 * 60 * 60

    case fresh
    case stale

    public static func decide(
        lastScanDate: Date?,
        now: Date,
        maximumAge: TimeInterval = CachedScanFreshness.maximumAge
    ) -> CachedScanFreshness {
        guard let lastScanDate, now.timeIntervalSince(lastScanDate) <= maximumAge else {
            return .stale
        }
        return .fresh
    }
}
