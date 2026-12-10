import Testing
import Foundation
@testable import MacCleanerCore

@Suite("AppUninstallerService Tests")
struct AppUninstallerServiceTests {

    private func makeTempDir() -> String {
        let dir = NSTemporaryDirectory()
        let path = (dir as NSString).appendingPathComponent("uninstall-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    @Test("应用本体只允许 Applications 直接或一层分类目录")
    func applicationBundleDepthPolicy() async throws {
        let temporary = URL(fileURLWithPath: makeTempDir(), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
        let category = applications.appendingPathComponent("Browsers", isDirectory: true)
        let deeper = category.appendingPathComponent("More", isDirectory: true)
        let direct = applications.appendingPathComponent("Direct.app", isDirectory: true)
        let nested = category.appendingPathComponent("Nested.app", isDirectory: true)
        let tooDeep = deeper.appendingPathComponent("TooDeep.app", isDirectory: true)
        for path in [direct, nested, tooDeep] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        }

        let executor = RecordingSecureDeletionExecutor()
        let service = makeDeletionTestService(
            applicationsRoot: applications.path,
            home: temporary.path,
            executor: executor
        )
        let directReport = await service.uninstall(
            app: try makeInstalledApp(at: direct, bundleID: "com.example.direct"),
            residualItems: []
        )
        let nestedReport = await service.uninstall(
            app: try makeInstalledApp(at: nested, bundleID: "com.example.nested"),
            residualItems: []
        )
        let deepReport = await service.uninstall(
            app: try makeInstalledApp(at: tooDeep, bundleID: "com.example.deep"),
            residualItems: []
        )

        #expect(directReport.appRemoved)
        #expect(nestedReport.appRemoved)
        #expect(!deepReport.appRemoved)
        #expect(executor.invocations.count == 2)
        #expect(FileManager.default.fileExists(atPath: tooDeep.path))
    }

    @Test("符号链接父目录逃逸和同名替换均拒绝卸载")
    func applicationBundleCanonicalAndIdentityGuards() async throws {
        let temporary = URL(fileURLWithPath: makeTempDir(), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
        let outside = temporary.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

        let escapedApp = outside.appendingPathComponent("Escaped.app", isDirectory: true)
        try FileManager.default.createDirectory(at: escapedApp, withIntermediateDirectories: true)
        let categoryLink = applications.appendingPathComponent("LinkedCategory", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: categoryLink, withDestinationURL: outside)
        let escapedOperationalPath = categoryLink.appendingPathComponent("Escaped.app")

        let replaced = applications.appendingPathComponent("Replaced.app", isDirectory: true)
        try FileManager.default.createDirectory(at: replaced, withIntermediateDirectories: true)
        let stale = try makeInstalledApp(at: replaced, bundleID: "com.example.replaced")
        try FileManager.default.removeItem(at: replaced)
        try FileManager.default.createDirectory(at: replaced, withIntermediateDirectories: true)

        let executor = RecordingSecureDeletionExecutor()
        let service = makeDeletionTestService(
            applicationsRoot: applications.path,
            home: temporary.path,
            executor: executor
        )
        let escaped = try makeInstalledApp(
            at: escapedOperationalPath,
            bundleID: "com.example.escaped"
        )
        let escapedReport = await service.uninstall(app: escaped, residualItems: [])
        let replacementReport = await service.uninstall(app: stale, residualItems: [])

        #expect(!escapedReport.appRemoved)
        #expect(!replacementReport.appRemoved)
        #expect(executor.invocations.isEmpty)
        #expect(FileManager.default.fileExists(atPath: escapedApp.path))
        #expect(FileManager.default.fileExists(atPath: replaced.path))
    }

    @Test("残留在扫描后被替换时不进入废纸篓")
    func residualIdentityChangeRefusesDeletion() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        // 创建一个真实的残留文件。
        let residualPath = (dir as NSString).appendingPathComponent("com.acme.notes.plist")
        FileManager.default.createFile(atPath: residualPath, contents: Data(count: 32))

        // 构造一个过时的身份（inode 明显不同），模拟扫描后文件已被替换。
        let staleIdentity = FileIdentity(device: 999_999, inode: 42, kind: .regularFile)
        let residual = ResidualItem(
            path: residualPath, name: "com.acme.notes.plist",
            size: 32, fileIdentity: staleIdentity
        )

        // app 身份为 nil，卸载 app 会被拒绝；重点是残留同样被拒绝。
        let app = InstalledApp(
            name: "Notes", bundleID: "com.acme.notes", version: "1.0",
            path: "/Applications/Notes.app", bundleSize: 1000, fileIdentity: nil
        )

        let executor = RecordingSecureDeletionExecutor()
        let service = AppUninstallerService(executor: executor)
        let report = await service.uninstall(app: app, residualItems: [residual])

        #expect(report.residualsRemoved == 0, "身份已变化的残留不应被删除")
        #expect(report.failures >= 1)
        #expect(executor.invocations.isEmpty)
        #expect(FileManager.default.fileExists(atPath: residualPath), "残留文件必须仍然存在")
    }

    @Test("身份缺失的残留不进入废纸篓")
    func residualWithoutIdentityRefused() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let residualPath = (dir as NSString).appendingPathComponent("com.acme.notes.plist")
        FileManager.default.createFile(atPath: residualPath, contents: Data(count: 32))

        let residual = ResidualItem(
            path: residualPath, name: "com.acme.notes.plist",
            size: 32, fileIdentity: nil
        )

        let app = InstalledApp(
            name: "Notes", bundleID: "com.acme.notes", version: "1.0",
            path: "/Applications/Notes.app", bundleSize: 1000, fileIdentity: nil
        )

        let executor = RecordingSecureDeletionExecutor()
        let service = AppUninstallerService(executor: executor)
        let report = await service.uninstall(app: app, residualItems: [residual])

        #expect(report.residualsRemoved == 0)
        #expect(executor.invocations.isEmpty)
        #expect(FileManager.default.fileExists(atPath: residualPath))
    }

    @Test("用户显式传入且身份匹配的非 exclusive 残留可进入废纸篓")
    func explicitlySelectedNonExclusiveResidualIsAccepted() async throws {
        let temporary = URL(fileURLWithPath: makeTempDir(), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let home = temporary.appendingPathComponent("Home", isDirectory: true)
        let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
        let caches = home.appendingPathComponent("Library/Caches", isDirectory: true)
        try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        let app = InstalledApp(
            name: "Missing",
            bundleID: "com.example.missing",
            version: "1.0",
            path: applications.appendingPathComponent("Missing.app").path,
            bundleSize: 1,
            fileIdentity: nil
        )
        let residualURL = caches.appendingPathComponent("com.example.shared")
        try Data(repeating: 0x1, count: 32).write(to: residualURL)
        let identity = try POSIXFileIdentityProvider().identity(at: residualURL.path)
        let residual = ResidualItem(
            path: residualURL.path,
            name: residualURL.lastPathComponent,
            size: 32,
            fileIdentity: identity,
            ownership: .heuristic,
            associatedApplicationKeys: [app.catalogKey],
            evidence: []
        )
        let executor = RecordingSecureDeletionExecutor()
        let service = makeDeletionTestService(
            applicationsRoot: applications.path,
            home: home.path,
            executor: executor
        )

        let report = await service.uninstall(
            app: app,
            residualItems: [residual],
            mode: .residualsOnly
        )

        #expect(report.residualsRemoved == 1)
        #expect(report.appRemoved == false)
        #expect(report.failures == 0)
        #expect(executor.invocations.count == 1)
        #expect(executor.invocations.first?.target.identity == identity)
        #expect(FileManager.default.fileExists(atPath: residualURL.path), "fake executor 不修改磁盘")
    }

    @Test("应用正在运行时不调用删除执行器")
    func runningApplicationSkipsExecutor() async throws {
        let temporary = URL(fileURLWithPath: makeTempDir(), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let home = temporary.appendingPathComponent("Home", isDirectory: true)
        let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
        let caches = home.appendingPathComponent("Library/Caches", isDirectory: true)
        try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        let app = InstalledApp(
            name: "Running",
            bundleID: "com.example.running",
            version: "1.0",
            path: applications.appendingPathComponent("Running.app").path,
            bundleSize: 1,
            fileIdentity: nil
        )
        let residualURL = caches.appendingPathComponent("com.example.running")
        try Data(repeating: 0x1, count: 32).write(to: residualURL)
        let identity = try POSIXFileIdentityProvider().identity(at: residualURL.path)
        let residual = ResidualItem(
            path: residualURL.path,
            name: residualURL.lastPathComponent,
            size: 32,
            fileIdentity: identity,
            ownership: .exclusive,
            associatedApplicationKeys: [app.catalogKey],
            evidence: []
        )
        let executor = RecordingSecureDeletionExecutor()
        let service = makeDeletionTestService(
            applicationsRoot: applications.path,
            home: home.path,
            executor: executor,
            runningApplications: AlwaysRunningApplicationQuery()
        )

        let report = await service.uninstall(app: app, residualItems: [residual])

        #expect(executor.invocations.isEmpty)
        #expect(report.appRemoved == false)
        #expect(report.appFailure?.error.contains("正在运行") == true)
        #expect(FileManager.default.fileExists(atPath: residualURL.path))
    }

    @Test("关联 key 为空或属于其他应用的残留必须拒绝")
    func mismatchedOrEmptyResidualAssociationIsRefused() async throws {
        let temporary = URL(fileURLWithPath: makeTempDir(), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let home = temporary.appendingPathComponent("Home", isDirectory: true)
        let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
        let caches = home.appendingPathComponent("Library/Caches", isDirectory: true)
        try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        let app = InstalledApp(
            name: "Target",
            bundleID: "com.example.target",
            version: "1.0",
            path: applications.appendingPathComponent("Target.app").path,
            bundleSize: 1,
            fileIdentity: nil
        )
        let other = InstalledApp(
            name: "Other",
            bundleID: "com.example.other",
            version: "1.0",
            path: applications.appendingPathComponent("Other.app").path,
            bundleSize: 1,
            fileIdentity: nil
        )
        let emptyURL = caches.appendingPathComponent("empty-association")
        let mismatchURL = caches.appendingPathComponent("mismatched-association")
        try Data(repeating: 0x1, count: 8).write(to: emptyURL)
        try Data(repeating: 0x2, count: 8).write(to: mismatchURL)
        let identityProvider = POSIXFileIdentityProvider()
        let empty = ResidualItem(
            path: emptyURL.path,
            name: emptyURL.lastPathComponent,
            size: 8,
            fileIdentity: try identityProvider.identity(at: emptyURL.path),
            ownership: .unknown,
            associatedApplicationKeys: [],
            evidence: []
        )
        let mismatch = ResidualItem(
            path: mismatchURL.path,
            name: mismatchURL.lastPathComponent,
            size: 8,
            fileIdentity: try identityProvider.identity(at: mismatchURL.path),
            ownership: .heuristic,
            associatedApplicationKeys: [other.catalogKey],
            evidence: []
        )
        let executor = RecordingSecureDeletionExecutor()
        let service = makeDeletionTestService(
            applicationsRoot: applications.path,
            home: home.path,
            executor: executor
        )

        let report = await service.uninstall(
            app: app,
            residualItems: [empty, mismatch]
        )

        #expect(report.residualsRemoved == 0)
        #expect(report.failures == 3, "应用本体和两个错误关联残留都应拒绝")
        #expect(executor.invocations.isEmpty)
        #expect(FileManager.default.fileExists(atPath: emptyURL.path))
        #expect(FileManager.default.fileExists(atPath: mismatchURL.path))
    }

    @Test("应用本体与残留共用同一 executor 且均使用 trash")
    func appAndResidualUseSameExecutor() async throws {
        let temporary = URL(fileURLWithPath: makeTempDir(), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let home = temporary.appendingPathComponent("Home", isDirectory: true)
        let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
        let caches = home.appendingPathComponent("Library/Caches", isDirectory: true)
        try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        let appURL = applications.appendingPathComponent("Target.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        let app = try makeInstalledApp(at: appURL, bundleID: "com.example.target")
        let residualURL = caches.appendingPathComponent("com.example.target")
        try Data(repeating: 0x2, count: 64).write(to: residualURL)
        let residualIdentity = try POSIXFileIdentityProvider().identity(at: residualURL.path)
        let residual = ResidualItem(
            path: residualURL.path,
            name: residualURL.lastPathComponent,
            size: 64,
            fileIdentity: residualIdentity,
            ownership: .exclusive,
            associatedApplicationKeys: [app.catalogKey],
            evidence: []
        )
        let executor = RecordingSecureDeletionExecutor()
        let service = makeDeletionTestService(
            applicationsRoot: applications.path,
            home: home.path,
            executor: executor
        )

        let report = await service.uninstall(app: app, residualItems: [residual])

        #expect(report.appRemoved)
        #expect(report.residualsRemoved == 1)
        #expect(report.failures == 0)
        #expect(report.bytesMovedToTrash == 65)
        #expect(executor.invocations.count == 2)
        #expect(executor.invocations[0].target.identity == app.fileIdentity)
        #expect(executor.invocations[1].target.identity == residualIdentity)
        #expect(executor.invocations.allSatisfy { invocation in
            if case .trash = invocation.mode { return true }
            return false
        })
        #expect(executor.invocations.allSatisfy { $0.expectedFingerprint == nil })
    }

    @Test("结构化 app/residual 失败原样保留 reason 与 recoveryPath")
    func structuredFailuresPassThrough() async throws {
        let temporary = URL(fileURLWithPath: makeTempDir(), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let home = temporary.appendingPathComponent("Home", isDirectory: true)
        let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
        let caches = home.appendingPathComponent("Library/Caches", isDirectory: true)
        try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        let appURL = applications.appendingPathComponent("Target.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        let app = try makeInstalledApp(at: appURL, bundleID: "com.example.target")
        let residualURL = caches.appendingPathComponent("com.example.target")
        try Data(repeating: 0x3, count: 64).write(to: residualURL)
        let residual = ResidualItem(
            path: residualURL.path,
            name: residualURL.lastPathComponent,
            size: 64,
            fileIdentity: try POSIXFileIdentityProvider().identity(at: residualURL.path),
            ownership: .exclusive,
            associatedApplicationKeys: [app.catalogKey],
            evidence: []
        )
        let appRecovery = temporary.appendingPathComponent("app-recovery").path
        let residualRecovery = temporary.appendingPathComponent("residual-recovery").path
        let appFailure = FailedItem(
            path: app.path,
            error: "app rollback failed",
            reason: .recoveryRequired,
            expectedSize: app.bundleSize,
            recoveryPath: appRecovery
        )
        let residualFailure = FailedItem(
            path: residual.path,
            error: "residual identity changed",
            reason: .identityChanged,
            expectedSize: residual.size,
            recoveryPath: residualRecovery
        )
        let executor = RecordingSecureDeletionExecutor(results: [
            .failed(appFailure),
            .failed(residualFailure),
        ])
        let service = makeDeletionTestService(
            applicationsRoot: applications.path,
            home: home.path,
            executor: executor
        )

        let report = await service.uninstall(app: app, residualItems: [residual])

        let reportedAppFailure = try #require(report.appFailure)
        let skipped = try #require(report.residualFailures.first)
        #expect(report.failures == 2)
        #expect(executor.invocations.count == 1)
        #expect(reportedAppFailure.reason == .recoveryRequired)
        #expect(reportedAppFailure.error == "app rollback failed")
        #expect(reportedAppFailure.recoveryPath == appRecovery)
        #expect(skipped.reason == .appNotRemoved)
        #expect(skipped.recoveryPath == nil)

        let residualExecutor = RecordingSecureDeletionExecutor(results: [
            .failed(residualFailure),
        ])
        let residualService = makeDeletionTestService(
            applicationsRoot: applications.path,
            home: home.path,
            executor: residualExecutor
        )
        let residualReport = await residualService.uninstall(
            app: app,
            residualItems: [residual],
            mode: .residualsOnly
        )
        let reportedResidualFailure = try #require(residualReport.residualFailures.first)
        #expect(residualExecutor.invocations.count == 1)
        #expect(residualExecutor.invocations[0].target.identity == residual.fileIdentity)
        #expect(reportedResidualFailure.reason == .identityChanged)
        #expect(reportedResidualFailure.error == "residual identity changed")
        #expect(reportedResidualFailure.recoveryPath == residualRecovery)
    }

    @Test("bytesMovedToTrash 只累加 verified movedToTrash 执行事实")
    func bytesMovedUsesOnlyVerifiedTrashFacts() async throws {
        let temporary = URL(fileURLWithPath: makeTempDir(), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let home = temporary.appendingPathComponent("Home", isDirectory: true)
        let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
        let caches = home.appendingPathComponent("Library/Caches", isDirectory: true)
        try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        let appURL = applications.appendingPathComponent("Target.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        let app = try makeInstalledApp(at: appURL, bundleID: "com.example.target")
        let residualURL = caches.appendingPathComponent("com.example.target")
        try Data(repeating: 0x4, count: 64).write(to: residualURL)
        let residual = ResidualItem(
            path: residualURL.path,
            name: residualURL.lastPathComponent,
            size: 64,
            fileIdentity: try POSIXFileIdentityProvider().identity(at: residualURL.path),
            ownership: .exclusive,
            associatedApplicationKeys: [app.catalogKey],
            evidence: []
        )
        let executor = RecordingSecureDeletionExecutor(results: [
            .cleaned(.movedToTrash(path: app.path, expectedSize: 10, verified: false)),
            .cleaned(.movedToTrash(path: residual.path, expectedSize: 64, verified: true)),
        ])
        let service = makeDeletionTestService(
            applicationsRoot: applications.path,
            home: home.path,
            executor: executor
        )

        let report = await service.uninstall(app: app, residualItems: [residual])

        #expect(report.appRemoved)
        #expect(report.residualsRemoved == 1)
        #expect(report.bytesMovedToTrash == 64)
    }

    @Test("UninstallReport 结构化失败计数与旧初始器保持一致")
    func uninstallReportFailureCountsRemainCompatible() {
        let legacy = UninstallReport(
            appName: "Legacy",
            appRemoved: false,
            residualsRemoved: 0,
            failures: 7,
            bytesMovedToTrash: 0
        )
        let failure = FailedItem(
            path: "/tmp/failure",
            error: "failed",
            reason: .unknown
        )
        let structured = UninstallReport(
            appName: "Structured",
            appRemoved: false,
            residualsRemoved: 0,
            appFailure: failure,
            residualFailures: [failure, failure],
            bytesMovedToTrash: 0
        )

        #expect(legacy.failures == 7)
        #expect(legacy.appFailure == nil)
        #expect(legacy.residualFailures.isEmpty)
        #expect(structured.failures == 3)
    }

    @Test("应用本体删除失败时不把残留提交给执行器")
    func appRemovalFailureSkipsEveryResidual() async throws {
        let fixture = try makeSkippedResidualFixture(residualCount: 2)
        defer { fixture.cleanup() }
        let executor = RecordingSecureDeletionExecutor(results: [
            .failed(FailedItem(
                path: fixture.app.path,
                error: "permission denied",
                reason: .permissionDenied,
                expectedSize: fixture.app.bundleSize
            )),
        ])
        let service = makeDeletionTestService(
            applicationsRoot: fixture.applications.path,
            home: fixture.home.path,
            executor: executor
        )

        let report = await service.uninstall(app: fixture.app, residualItems: fixture.residuals)

        #expect(report.appRemoved == false)
        #expect(report.residualsRemoved == 0)
        #expect(executor.invocations.count == 1)
        #expect(executor.invocations[0].target.identity == fixture.app.fileIdentity)
        #expect(report.residualFailures.map(\.path) == fixture.residuals.map(\.path))
        #expect(report.residualFailures.allSatisfy {
            $0.reason == .appNotRemoved && $0.error == "应用本体未移除，已跳过"
        })
        #expect(report.completionTitle == "未能卸载")
        for url in fixture.residualURLs {
            #expect(FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test("应用本体身份缺失时同样不删除残留")
    func missingAppIdentitySkipsEveryResidual() async throws {
        let fixture = try makeSkippedResidualFixture(residualCount: 2)
        defer { fixture.cleanup() }
        let executor = RecordingSecureDeletionExecutor()
        let service = makeDeletionTestService(
            applicationsRoot: fixture.applications.path,
            home: fixture.home.path,
            executor: executor
        )

        let report = await service.uninstall(
            app: fixture.app.withFileIdentity(nil),
            residualItems: fixture.residuals
        )

        #expect(report.appRemoved == false)
        #expect(report.appFailure?.reason == .identityUnavailable)
        #expect(report.residualsRemoved == 0)
        #expect(executor.invocations.isEmpty)
        #expect(report.residualFailures.map(\.path) == fixture.residuals.map(\.path))
        #expect(report.residualFailures.allSatisfy { $0.reason == .appNotRemoved })
        #expect(report.completionTitle == "未能卸载")
        for url in fixture.residualURLs {
            #expect(FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test("只清理残留时执行器收不到应用本体")
    func residualsOnlyModeNeverSubmitsApplication() async throws {
        let fixture = try makeSkippedResidualFixture(residualCount: 1)
        defer { fixture.cleanup() }
        let executor = RecordingSecureDeletionExecutor()
        let service = makeDeletionTestService(
            applicationsRoot: fixture.applications.path,
            home: fixture.home.path,
            executor: executor
        )

        let report = await service.uninstall(
            app: fixture.app,
            residualItems: fixture.residuals,
            mode: .residualsOnly
        )

        #expect(report.appRemoved == false)
        #expect(report.appFailure == nil)
        #expect(report.residualsRemoved == 1)
        #expect(executor.invocations.count == 1)
        #expect(executor.invocations[0].target.identity == fixture.residuals[0].fileIdentity)
        #expect(report.completionTitle == "已卸载")
        #expect(FileManager.default.fileExists(atPath: fixture.app.path))
    }

    @Test("成功移除应用时报告标题是已卸载")
    func successfulRemovalUsesCompletedTitle() {
        let report = UninstallReport(
            appName: "Demo",
            appRemoved: true,
            residualsRemoved: 1,
            failures: 0,
            bytesMovedToTrash: 10
        )
        #expect(report.completionTitle == "已卸载")
    }

    @Test("三种卸载结果对应三种标题")
    func completionTitlesDistinguishOutcomes() {
        let failed = UninstallReport(
            appName: "Demo",
            appRemoved: false,
            residualsRemoved: 0,
            failures: 1,
            bytesMovedToTrash: 0
        )
        let partial = UninstallReport(
            appName: "Demo",
            appRemoved: true,
            residualsRemoved: 1,
            appFailure: nil,
            residualFailures: [
                FailedItem(path: "/tmp/left", error: "仍在使用", reason: .fileInUse, expectedSize: 1),
            ],
            bytesMovedToTrash: 4
        )
        let completed = UninstallReport(
            appName: "Demo",
            appRemoved: true,
            residualsRemoved: 1,
            failures: 0,
            bytesMovedToTrash: 4
        )
        #expect(failed.completionTitle == "未能卸载")
        #expect(partial.completionTitle == "部分完成")
        #expect(completed.completionTitle == "已卸载")
    }
}

private struct SkippedResidualFixture {
    let home: URL
    let applications: URL
    let app: InstalledApp
    let residuals: [ResidualItem]
    let residualURLs: [URL]

    func cleanup() {
        try? FileManager.default.removeItem(at: home.deletingLastPathComponent())
    }
}

private func makeSkippedResidualFixture(residualCount: Int) throws -> SkippedResidualFixture {
    let temporary = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("uninstall-skip-\(UUID().uuidString)", isDirectory: true)
    let home = temporary.appendingPathComponent("Home", isDirectory: true)
    let applications = temporary.appendingPathComponent("Applications", isDirectory: true)
    let caches = home.appendingPathComponent("Library/Caches", isDirectory: true)
    try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
    let appURL = applications.appendingPathComponent("Target.app", isDirectory: true)
    try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
    let app = try makeInstalledApp(at: appURL, bundleID: "com.example.target")
    var residuals: [ResidualItem] = []
    var residualURLs: [URL] = []
    for index in 0..<residualCount {
        let residualURL = caches.appendingPathComponent("com.example.target.\(index)")
        try Data(repeating: 0x5, count: 32).write(to: residualURL)
        residualURLs.append(residualURL)
        residuals.append(ResidualItem(
            path: residualURL.path,
            name: residualURL.lastPathComponent,
            size: 32,
            fileIdentity: try POSIXFileIdentityProvider().identity(at: residualURL.path),
            ownership: .exclusive,
            associatedApplicationKeys: [app.catalogKey],
            evidence: []
        ))
    }
    return SkippedResidualFixture(
        home: home,
        applications: applications,
        app: app,
        residuals: residuals,
        residualURLs: residualURLs
    )
}

private struct AlwaysRunningApplicationQuery: RunningApplicationQuerying {
    func isRunning(bundlePath: String) -> Bool { true }
    func requestQuit(bundlePath: String) {}
}

private func makeDeletionTestService(
    applicationsRoot: String,
    home: String,
    executor: any SecureDeletionExecuting = RecordingSecureDeletionExecutor(),
    runningApplications: any RunningApplicationQuerying = IdleRunningApplicationQuery()
) -> AppUninstallerService {
    let catalogStore = ApplicationCatalogStore(roots: [applicationsRoot])
    let roots = ApplicationAssociationRuleStore.defaultRootURLs(homeDirectory: home)
    return AppUninstallerService(
        catalogStore: catalogStore,
        residualSnapshotStore: ResidualDiscoverySnapshotStore(
            builder: ResidualDiscoverySnapshotBuilder(
                rootURLs: roots,
                ruleStore: ApplicationAssociationRuleStore(rootURLs: roots)
            )
        ),
        configuredApplicationRoots: [applicationsRoot],
        identityProvider: POSIXFileIdentityProvider(),
        homeDirectory: home,
        executor: executor,
        runningApplications: runningApplications
    )
}

private func makeInstalledApp(at url: URL, bundleID: String) throws -> InstalledApp {
    let path = url.resolvingSymlinksInPath().standardizedFileURL.path
    return InstalledApp(
        catalogKey: ApplicationCatalogKey(
            bundleIdentifier: bundleID,
            canonicalPath: path
        ),
        name: url.deletingPathExtension().lastPathComponent,
        executableName: nil,
        bundleID: bundleID,
        version: "1.0",
        path: url.path,
        bundleSize: 1,
        iconPath: nil,
        vendorToken: "example",
        productToken: url.deletingPathExtension().lastPathComponent.lowercased(),
        fileIdentity: try POSIXFileIdentityProvider().identity(at: url.path)
    )
}

@Suite("App display name resolution")
struct AppDisplayNameTests {
    private func makeFixtureApp(
        infoPlist: [String: Any],
        localizedStrings: [String: String]? = nil
    ) throws -> (path: String, plist: [String: Any], bundle: Bundle?) {
        let root = NSTemporaryDirectory()
            .appending("appname-test-\(UUID().uuidString)/DemoApp.app/Contents")
        let resources = (root as NSString).appendingPathComponent("Resources")
        try FileManager.default.createDirectory(atPath: resources, withIntermediateDirectories: true)

        let plistData = try PropertyListSerialization.data(
            fromPropertyList: infoPlist, format: .xml, options: 0
        )
        try plistData.write(to: URL(fileURLWithPath: (root as NSString).appendingPathComponent("Info.plist")))

        if let localizedStrings {
            let lproj = (resources as NSString).appendingPathComponent("zh-Hans.lproj")
            try FileManager.default.createDirectory(atPath: lproj, withIntermediateDirectories: true)
            let stringsData = try PropertyListSerialization.data(
                fromPropertyList: localizedStrings, format: .xml, options: 0
            )
            try stringsData.write(to: URL(fileURLWithPath: (lproj as NSString).appendingPathComponent("InfoPlist.strings")))
        }

        let appPath = (root as NSString).deletingLastPathComponent
        return (appPath, infoPlist, Bundle(path: appPath))
    }

    @Test("本地化 InfoPlist.strings 的显示名优先于 CFBundleName")
    func prefersLocalizedDisplayName() throws {
        let fixture = try makeFixtureApp(
            infoPlist: [
                "CFBundleIdentifier": "com.example.demo",
                "CFBundleName": "wechatwebdevtools",
            ],
            localizedStrings: ["CFBundleDisplayName": "微信开发者工具"]
        )
        defer { try? FileManager.default.removeItem(atPath: (fixture.path as NSString).deletingLastPathComponent) }

        let name = AppUninstallerService.resolvedName(
            plist: fixture.plist, bundle: fixture.bundle, path: fixture.path
        )
        #expect(name == "微信开发者工具")
    }

    @Test("无本地化时 CFBundleDisplayName 优先于 CFBundleName")
    func prefersDisplayNameOverBundleName() throws {
        let fixture = try makeFixtureApp(
            infoPlist: [
                "CFBundleIdentifier": "com.example.demo",
                "CFBundleName": "demo",
                "CFBundleDisplayName": "Demo App",
            ]
        )
        defer { try? FileManager.default.removeItem(atPath: (fixture.path as NSString).deletingLastPathComponent) }

        let name = AppUninstallerService.resolvedName(
            plist: fixture.plist, bundle: fixture.bundle, path: fixture.path
        )
        #expect(name == "Demo App")
    }

    @Test("全部缺失时回退到文件名")
    func fallsBackToFileName() {
        let name = AppUninstallerService.resolvedName(
            plist: ["CFBundleIdentifier": "com.example.demo"],
            bundle: nil,
            path: "/Applications/DemoApp.app"
        )
        #expect(name == "DemoApp")
    }
}
