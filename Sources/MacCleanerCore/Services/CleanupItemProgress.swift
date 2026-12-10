import Foundation

/// 当前清理任务的条目进度。`Deleter` 在每条目开始时上报；
/// 没有外层任务时调用为空操作。
public enum CleanupItemProgress {
    @TaskLocal public static var current: (@Sendable (String, Int, Int) -> Void)?

    public static func report(_ name: String, completed: Int, total: Int) {
        current?(name, completed, total)
    }
}
