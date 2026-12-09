import Foundation

/// 完全磁盘访问探测。扫描开始前和窗口重新激活时各问一次。
@MainActor
@Observable
final class ScanPermissionCoordinator {
    private let hasAccess: () -> Bool
    private var startWhenContinuing = false
    private(set) var hasFullDiskAccess: Bool
    var isGuidePresented: Bool

    init(hasAccess: @escaping () -> Bool = { PermissionChecker.hasFullDiskAccess() }) {
        self.hasAccess = hasAccess
        let granted = hasAccess()
        self.hasFullDiskAccess = granted
        self.isGuidePresented = !granted
    }

    func refresh() {
        hasFullDiskAccess = hasAccess()
        if hasFullDiskAccess {
            isGuidePresented = false
        }
    }

    /// 未授权时先进入引导，不开始扫描。
    func allowScan() -> Bool {
        refresh()
        if hasFullDiskAccess {
            startWhenContinuing = false
            return true
        }
        startWhenContinuing = true
        isGuidePresented = true
        return false
    }

    /// “仍然继续”。有被拦住的扫描时返回 true，调用方再开始扫描。
    func continueAnyway() -> Bool {
        isGuidePresented = false
        let shouldStart = startWhenContinuing
        startWhenContinuing = false
        return shouldStart
    }
}
