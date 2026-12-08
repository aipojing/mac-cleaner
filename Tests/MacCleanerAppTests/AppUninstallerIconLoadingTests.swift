import AppKit
import Foundation
import MacCleanerCore
import Testing
@testable import DevClean

private func iconLoadedCount(_ events: [AppUninstallerScanStateEvent]) -> Int {
    events.filter { if case .iconLoaded = $0 { true } else { false } }.count
}

@MainActor
@Suite("应用卸载器图标加载")
struct AppUninstallerIconLoadingTests {
    @Test("显示磁盘缓存列表时立即加载图标，无需等待 discovered 事件")
    func diskCachedListSchedulesIconsWithoutDiscovery() async {
        let apps = (0..<3).map { makeApp("com.example.cached-icon-\($0)") }
        let images = apps.indices.map { NSImage(size: NSSize(width: 40 + $0, height: 40 + $0)) }
        let provider = GatedAsyncApplicationIconProvider(images: images)
        let cache = InMemorySnapshotCache(initial: makeSnapshot(apps: apps))
        let service = ControlledApplicationScanService()
        let recorder = ScanStateRecorder()
        let viewModel = AppUninstallerViewModel(
            service: service,
            iconProvider: provider,
            snapshotCache: cache
        ) { event in
            await recorder.record(event)
        }

        viewModel.loadApps()
        await recorder.waitUntil { $0.contains(.diskCacheShown) }
        await provider.waitUntilCallCount(apps.count)
        for call in 1...apps.count { provider.release(call: call) }
        await recorder.waitUntil { iconLoadedCount($0) == apps.count }

        #expect(viewModel.isShowingCachedResults)
        for app in apps {
            #expect(images.contains { $0 === viewModel.cachedIcon(for: app) })
        }

        await service.waitUntilRequestCount(1)
        await service.finish(makeSnapshot(apps: apps), request: 1)
        await recorder.waitUntil { $0.contains { if case .completed = $0 { true } else { false } } }
        #expect(provider.callCount == apps.count)
    }

    @Test("再次进入页面：缓存列表立即复用已加载图标，不再重复请求 provider")
    func reentryReusesLoadedIcons() async {
        let apps = (0..<2).map { makeApp("com.example.reentry-icon-\($0)") }
        let images = apps.indices.map { NSImage(size: NSSize(width: 50 + $0, height: 50 + $0)) }
        let provider = GatedAsyncApplicationIconProvider(images: images)
        let service = ControlledApplicationScanService()
        let recorder = ScanStateRecorder()
        let viewModel = AppUninstallerViewModel(
            service: service,
            iconProvider: provider
        ) { event in
            await recorder.record(event)
        }

        viewModel.loadApps()
        await service.waitUntilRequestCount(1)
        for app in apps { await service.emit(.discovered(app), request: 1) }
        await provider.waitUntilCallCount(apps.count)
        for call in 1...apps.count { provider.release(call: call) }
        await recorder.waitUntil { iconLoadedCount($0) == apps.count }
        await service.finish(makeSnapshot(apps: apps), request: 1)
        await recorder.waitUntil { $0.contains { if case .completed = $0 { true } else { false } } }
        let loaded = apps.map { viewModel.cachedIcon(for: $0) }

        await viewModel.endSession().value
        viewModel.loadApps()
        await service.waitUntilRequestCount(2)
        #expect(viewModel.isShowingCachedResults)
        for (app, image) in zip(apps, loaded) {
            #expect(viewModel.cachedIcon(for: app) === image)
        }

        for app in apps { await service.emit(.discovered(app), request: 2) }
        await recorder.waitUntil { events in
            events.filter { if case .discovered = $0 { true } else { false } }.count == apps.count * 2
        }
        await service.finish(makeSnapshot(apps: apps), request: 2)
        await recorder.waitUntil { events in
            events.filter { if case .completed = $0 { true } else { false } }.count == 2
        }
        #expect(provider.callCount == apps.count)
        for (app, image) in zip(apps, loaded) {
            #expect(viewModel.cachedIcon(for: app) === image)
        }
    }

    @Test("缓存列表发起的在途图标在会话结束后完成会被拒绝，新会话重新加载")
    func staleCachedListIconIsRejected() async {
        let app = makeApp("com.example.stale-cached-icon")
        let staleImage = NSImage(size: NSSize(width: 61, height: 61))
        let freshImage = NSImage(size: NSSize(width: 62, height: 62))
        let provider = GatedAsyncApplicationIconProvider(images: [staleImage, freshImage])
        let cache = InMemorySnapshotCache(initial: makeSnapshot(apps: [app]))
        let service = ControlledApplicationScanService()
        let recorder = ScanStateRecorder()
        let viewModel = AppUninstallerViewModel(
            service: service,
            iconProvider: provider,
            snapshotCache: cache
        ) { event in
            await recorder.record(event)
        }

        viewModel.loadApps()
        await provider.waitUntilCallCount(1)
        viewModel.endSession()
        provider.release(call: 1)
        await recorder.waitUntil { $0.contains(.staleIconCompletionRejected(app.catalogKey)) }
        #expect(viewModel.cachedIcon(for: app) !== staleImage)

        viewModel.loadApps()
        await service.waitUntilRequestCount(2)
        await service.emit(.discovered(app), request: 2)
        await provider.waitUntilCallCount(2)
        provider.release(call: 2)
        await recorder.waitUntil { $0.contains(.iconLoaded(app.catalogKey)) }
        #expect(viewModel.cachedIcon(for: app) === freshImage)
        await service.finish(makeSnapshot(apps: [app]), request: 2)
        await service.finish(makeSnapshot(apps: [app]), request: 1)
    }

    @Test("扫描结果中已不存在的应用不再保留图标")
    func iconsOfRemovedAppsArePruned() async {
        let kept = makeApp("com.example.kept-icon")
        let removed = makeApp("com.example.removed-icon")
        let images = [NSImage(size: NSSize(width: 70, height: 70)), NSImage(size: NSSize(width: 71, height: 71))]
        let provider = GatedAsyncApplicationIconProvider(images: images)
        let service = ControlledApplicationScanService()
        let recorder = ScanStateRecorder()
        let viewModel = AppUninstallerViewModel(
            service: service,
            iconProvider: provider
        ) { event in
            await recorder.record(event)
        }

        viewModel.loadApps()
        await service.waitUntilRequestCount(1)
        await service.emit(.discovered(kept), request: 1)
        await service.emit(.discovered(removed), request: 1)
        await provider.waitUntilCallCount(2)
        provider.release(call: 1)
        provider.release(call: 2)
        await recorder.waitUntil { iconLoadedCount($0) == 2 }
        #expect(images.contains { $0 === viewModel.cachedIcon(for: removed) })

        await service.finish(makeSnapshot(apps: [kept]), request: 1)
        await recorder.waitUntil { $0.contains { if case .completed = $0 { true } else { false } } }
        #expect(!images.contains { $0 === viewModel.cachedIcon(for: removed) })
        #expect(images.contains { $0 === viewModel.cachedIcon(for: kept) })
    }
}
