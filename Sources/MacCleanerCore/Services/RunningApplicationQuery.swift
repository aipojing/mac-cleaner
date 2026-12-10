import Foundation

/// 卸载前查询应用是否仍在运行。Core 不依赖 AppKit，由调用方注入实现。
public protocol RunningApplicationQuerying: Sendable {
    func isRunning(bundlePath: String) -> Bool
    func requestQuit(bundlePath: String)
}

/// 测试与未注入时的默认实现：视为没有应用在运行。
public struct IdleRunningApplicationQuery: RunningApplicationQuerying {
    public init() {}

    public func isRunning(bundlePath: String) -> Bool { false }

    public func requestQuit(bundlePath: String) {}
}
