import Foundation

/// 定时扫描配置
public struct ScheduledScanConfig: Codable, Sendable {
    /// 是否启用定时扫描
    public let enabled: Bool
    /// 扫描间隔（秒）
    public let intervalSeconds: Int
    /// 低磁盘空间阈值（百分比，低于此值触发通知）
    public let lowSpaceThresholdPercent: Double
    /// 是否启用低磁盘空间通知
    public let notifyOnLowSpace: Bool
    /// 上次扫描时间
    public let lastScanDate: Date?
    /// 上次完成扫描的候选字节数。取消或失败不更新。
    public let lastScanCandidateBytes: Int64

    public init(
        enabled: Bool = false,
        intervalSeconds: Int = 86400,
        lowSpaceThresholdPercent: Double = 10,
        notifyOnLowSpace: Bool = true,
        lastScanDate: Date? = nil,
        lastScanCandidateBytes: Int64 = 0
    ) {
        self.enabled = enabled
        self.intervalSeconds = intervalSeconds
        self.lowSpaceThresholdPercent = lowSpaceThresholdPercent
        self.notifyOnLowSpace = notifyOnLowSpace
        self.lastScanDate = lastScanDate
        self.lastScanCandidateBytes = lastScanCandidateBytes
    }

    /// 每日扫描
    public static let daily = ScheduledScanConfig(enabled: true, intervalSeconds: 86400)
    /// 每周扫描
    public static let weekly = ScheduledScanConfig(enabled: true, intervalSeconds: 604800)
    /// 已禁用
    public static let disabled = ScheduledScanConfig(enabled: false)

    public func withLastScanDate(_ date: Date) -> ScheduledScanConfig {
        ScheduledScanConfig(
            enabled: enabled,
            intervalSeconds: intervalSeconds,
            lowSpaceThresholdPercent: lowSpaceThresholdPercent,
            notifyOnLowSpace: notifyOnLowSpace,
            lastScanDate: date,
            lastScanCandidateBytes: lastScanCandidateBytes
        )
    }

    public func withCompletedScan(date: Date, candidateBytes: Int64) -> ScheduledScanConfig {
        ScheduledScanConfig(
            enabled: enabled,
            intervalSeconds: intervalSeconds,
            lowSpaceThresholdPercent: lowSpaceThresholdPercent,
            notifyOnLowSpace: notifyOnLowSpace,
            lastScanDate: date,
            lastScanCandidateBytes: candidateBytes
        )
    }

    public func withSettings(
        enabled: Bool,
        intervalSeconds: Int,
        lowSpaceThresholdPercent: Double,
        notifyOnLowSpace: Bool
    ) -> ScheduledScanConfig {
        ScheduledScanConfig(
            enabled: enabled,
            intervalSeconds: intervalSeconds,
            lowSpaceThresholdPercent: lowSpaceThresholdPercent,
            notifyOnLowSpace: notifyOnLowSpace,
            lastScanDate: lastScanDate,
            lastScanCandidateBytes: lastScanCandidateBytes
        )
    }

    public func withEnabled(_ enabled: Bool) -> ScheduledScanConfig {
        ScheduledScanConfig(
            enabled: enabled,
            intervalSeconds: intervalSeconds,
            lowSpaceThresholdPercent: lowSpaceThresholdPercent,
            notifyOnLowSpace: notifyOnLowSpace,
            lastScanDate: lastScanDate,
            lastScanCandidateBytes: lastScanCandidateBytes
        )
    }

    private enum CodingKeys: String, CodingKey {
        case enabled
        case intervalSeconds
        case lowSpaceThresholdPercent
        case notifyOnLowSpace
        case lastScanDate
        case lastScanCandidateBytes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decode(Bool.self, forKey: .enabled)
        intervalSeconds = try container.decode(Int.self, forKey: .intervalSeconds)
        lowSpaceThresholdPercent = try container.decode(Double.self, forKey: .lowSpaceThresholdPercent)
        notifyOnLowSpace = try container.decode(Bool.self, forKey: .notifyOnLowSpace)
        lastScanDate = try container.decodeIfPresent(Date.self, forKey: .lastScanDate)
        lastScanCandidateBytes = try container.decodeIfPresent(Int64.self, forKey: .lastScanCandidateBytes) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(enabled, forKey: .enabled)
        try container.encode(intervalSeconds, forKey: .intervalSeconds)
        try container.encode(lowSpaceThresholdPercent, forKey: .lowSpaceThresholdPercent)
        try container.encode(notifyOnLowSpace, forKey: .notifyOnLowSpace)
        try container.encodeIfPresent(lastScanDate, forKey: .lastScanDate)
        try container.encode(lastScanCandidateBytes, forKey: .lastScanCandidateBytes)
    }
}
