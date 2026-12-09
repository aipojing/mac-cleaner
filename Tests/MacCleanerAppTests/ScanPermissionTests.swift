import Testing
@testable import DevClean

@MainActor
@Suite("扫描前的权限引导")
struct ScanPermissionTests {
    @Test("未授权时开始扫描先进入引导，仍然继续后才开始")
    func guideBeforeScan() {
        let probe = AccessProbe()
        let coordinator = ScanPermissionCoordinator(hasAccess: { probe.granted })
        #expect(coordinator.isGuidePresented)
        #expect(!coordinator.allowScan())
        #expect(coordinator.isGuidePresented)
        #expect(coordinator.continueAnyway())
        #expect(!coordinator.isGuidePresented)
    }

    @Test("探测结果从未授权变为已授权后，横幅状态随之更新")
    func bannerFollowsAccess() {
        let probe = AccessProbe()
        let coordinator = ScanPermissionCoordinator(hasAccess: { probe.granted })
        #expect(!coordinator.hasFullDiskAccess)
        probe.granted = true
        coordinator.refresh()
        #expect(coordinator.hasFullDiskAccess)
        #expect(!coordinator.isGuidePresented)
    }
}

private final class AccessProbe {
    var granted = false
}
