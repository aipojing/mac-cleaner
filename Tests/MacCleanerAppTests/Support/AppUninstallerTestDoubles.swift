import AppKit
import Foundation
import MacCleanerCore
@testable import DevClean

// 应用卸载器 ViewModel 测试共用的替身与夹具。

func makeApp(_ bundleID: String, suffix: String = "") -> InstalledApp {
    let path = "/Applications/\(bundleID)\(suffix).app"
    return InstalledApp(
        catalogKey: ApplicationCatalogKey(bundleIdentifier: bundleID, canonicalPath: path),
        name: bundleID + suffix,
        executableName: "\(bundleID)\(suffix)",
        bundleID: bundleID,
        version: "1.0",
        path: path,
        bundleSize: 100,
        iconPath: nil,
        vendorToken: "example",
        productToken: suffix.isEmpty ? "app" : suffix,
        fileIdentity: nil
    )
}

func makeResiduals(label: String, size: Int64 = 10) -> AppResidualFiles {
    let inode = label.utf8.reduce(UInt64(1)) { $0 &* 31 &+ UInt64($1) }
    return AppResidualFiles(groups: [
        ResidualGroup(id: label, label: label, items: [
            ResidualItem(
                path: "/tmp/\(label).plist",
                name: "\(label).plist",
                size: size,
                fileIdentity: FileIdentity(device: 1, inode: inode, kind: .regularFile),
                ownership: .exclusive,
                associatedApplicationKeys: [],
                evidence: []
            ),
        ]),
    ])
}

func makeSnapshot(
    apps: [InstalledApp],
    residualsByKey: [ApplicationCatalogKey: AppResidualFiles] = [:]
) -> ApplicationScanSnapshot {
    let catalog = InstalledApplicationCatalog(applications: apps)
    let residuals = ResidualDiscoverySnapshot(
        residualsByApplicationKey: residualsByKey,
        rootSignatures: [:],
        catalogGeneration: catalog.generation,
        scannedAt: .now,
        enumerationMetrics: ResidualDiscoveryEnumerationMetrics(
            rootEnumerationCounts: [:],
            vendorEnumerationCounts: [:],
            launchPlistParseCount: 0,
            candidateAssociationCount: 0,
            plannedTraversalRootCount: 0
        ),
        candidateFacts: [],
        diagnostics: []
    )
    return ApplicationScanSnapshot(
        catalog: catalog,
        residuals: residuals,
        startedAt: .now,
        completedAt: .now
    )
}

actor ScanStateRecorder {
    private var events: [AppUninstallerScanStateEvent] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func record(_ event: AppUninstallerScanStateEvent) {
        events.append(event)
        let continuations = waiters
        waiters.removeAll()
        continuations.forEach { $0.resume() }
    }

    func waitUntil(_ predicate: @escaping @Sendable ([AppUninstallerScanStateEvent]) -> Bool) async {
        while !predicate(events) {
            await withCheckedContinuation { waiters.append($0) }
        }
    }
}

final class GatedAsyncApplicationIconProvider: ApplicationIconProviding, @unchecked Sendable {
    private let lock = NSLock()
    private let images: [NSImage]
    private var calls = 0
    private var active = 0
    private var maximumActive = 0
    private var continuations: [Int: CheckedContinuation<NSImage, Never>] = [:]
    private var releasedCalls: Set<Int> = []
    private var callWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    init(images: [NSImage]) {
        self.images = images
    }

    var callCount: Int { lock.withLock { calls } }
    var maximumActiveCount: Int { lock.withLock { maximumActive } }

    func icon(for app: InstalledApp) async -> NSImage {
        _ = app
        let call = lock.withLock { () -> Int in
            calls += 1
            active += 1
            maximumActive = max(maximumActive, active)
            let ready = callWaiters.filter { calls >= $0.0 }
            callWaiters.removeAll { calls >= $0.0 }
            ready.forEach { $0.1.resume() }
            return calls
        }
        return await withCheckedContinuation { continuation in
            let immediate = lock.withLock { () -> NSImage? in
                if releasedCalls.remove(call) != nil {
                    active -= 1
                    return images[call - 1]
                }
                continuations[call] = continuation
                return nil
            }
            if let immediate { continuation.resume(returning: immediate) }
        }
    }

    func waitUntilCallCount(_ count: Int) async {
        if callCount >= count { return }
        await withCheckedContinuation { continuation in
            lock.withLock {
                if calls >= count {
                    continuation.resume()
                } else {
                    callWaiters.append((count, continuation))
                }
            }
        }
    }

    func release(call: Int) {
        let result = lock.withLock { () -> (CheckedContinuation<NSImage, Never>, NSImage)? in
            if let continuation = continuations.removeValue(forKey: call) {
                active -= 1
                return (continuation, images[call - 1])
            }
            releasedCalls.insert(call)
            return nil
        }
        if let (continuation, image) = result {
            continuation.resume(returning: image)
        }
    }
}

struct ImmediateTestApplicationIconProvider: ApplicationIconProviding {
    func icon(for app: InstalledApp) async -> NSImage {
        _ = app
        return NSImage(size: NSSize(width: 32, height: 32))
    }
}

final class InMemorySnapshotCache: ApplicationScanSnapshotCaching, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ApplicationScanSnapshot?
    private var saves: [ApplicationScanSnapshot] = []

    init(initial: ApplicationScanSnapshot?) { stored = initial }

    var savedResidualLabels: [String] {
        lock.withLock {
            saves.flatMap { snapshot in
                snapshot.catalog.applications.flatMap {
                    snapshot.residuals.residuals(for: $0.catalogKey).groups.map(\.id)
                }
            }
        }
    }

    func load() -> ApplicationScanSnapshot? { lock.withLock { stored } }

    func save(_ snapshot: ApplicationScanSnapshot) {
        lock.withLock {
            stored = snapshot
            saves.append(snapshot)
        }
    }

    func clear() { lock.withLock { stored = nil } }

    func waitUntilSaveCount(_ count: Int) async {
        while lock.withLock({ saves.count }) < count {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

actor ControlledApplicationScanService: AppUninstalling {
    private struct Request {
        let handler: (@Sendable (ApplicationScanEvent) -> Void)?
        let continuation: CheckedContinuation<ApplicationScanSnapshot, Never>
    }

    private var requests: [Int: Request] = [:]
    private var requestWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private(set) var scanCallCount = 0
    private(set) var findResidualsCallCount = 0
    private(set) var uninstallCallCount = 0

    func refreshApplications() async {}

    func scanApplications(
        onEvent: (@Sendable (ApplicationScanEvent) -> Void)?
    ) async -> ApplicationScanSnapshot {
        scanCallCount += 1
        let requestNumber = scanCallCount
        let ready = requestWaiters.filter { requestNumber >= $0.0 }
        requestWaiters.removeAll { requestNumber >= $0.0 }
        ready.forEach { $0.1.resume() }
        return await withCheckedContinuation { continuation in
            requests[requestNumber] = Request(handler: onEvent, continuation: continuation)
        }
    }

    func findResiduals(for app: InstalledApp) async -> AppResidualFiles {
        findResidualsCallCount += 1
        return AppResidualFiles(groups: [])
    }

    func uninstall(
        app: InstalledApp,
        residualItems: [ResidualItem],
        mode: UninstallMode
    ) async -> UninstallReport {
        uninstallCallCount += 1
        return UninstallReport(
            appName: app.name,
            appRemoved: false,
            residualsRemoved: 0,
            failures: 1,
            bytesMovedToTrash: 0
        )
    }

    func waitUntilRequestCount(_ count: Int) async {
        guard scanCallCount < count else { return }
        await withCheckedContinuation { requestWaiters.append((count, $0)) }
    }

    func emit(_ event: ApplicationScanEvent, request: Int) {
        requests[request]?.handler?(event)
    }

    func finish(_ snapshot: ApplicationScanSnapshot, request: Int) {
        requests.removeValue(forKey: request)?.continuation.resume(returning: snapshot)
    }
}
