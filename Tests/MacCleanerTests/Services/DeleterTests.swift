import Testing
import Foundation
import Darwin
@testable import MacCleanerCore

/// 测试专用策略目录：只允许测试临时目录。
/// 漂移强制开关与生产目录一致：只对 large-files 开启。
struct TestDeletionPolicyCatalog: DeletionPolicyProviding {
    let allowedRoots: [String]

    func policy(for module: ModuleIdentifier) -> DeletionPolicy {
        DeletionPolicy(
            allowedRoots: allowedRoots,
            protectedExactPaths: ["/"],
            protectedSubtrees: ["/System", "/usr/bin", "/usr/lib", "/bin", "/sbin"],
            rejectOnContentDrift: module == .largeFiles
        )
    }
}

@Suite("Deleter Tests")
struct DeleterTests {
    private let identityProvider = POSIXFileIdentityProvider()

    private func createTempDir() -> String {
        let dir = NSTemporaryDirectory()
        let path = (dir as NSString).appendingPathComponent("deleter-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    private func createTempFile(in dir: String? = nil, name: String = "test.txt", size: Int64 = 1024) -> String {
        let base = dir ?? createTempDir()
        let filePath = (base as NSString).appendingPathComponent(name)
        FileManager.default.createFile(atPath: filePath, contents: Data(count: Int(size)))
        return filePath
    }

    private func allocatedBytes(at path: String) -> Int64 {
        var status = stat()
        guard lstat(path, &status) == 0 else { return 0 }
        return max(0, Int64(status.st_blocks)) * 512
    }

    private func cleanupPath(_ path: String) {
        try? FileManager.default.removeItem(atPath: path)
    }

    private func makeDeleter(
        allowedRoots: [String],
        executor: (any SecureDeletionExecuting)? = nil
    ) -> Deleter {
        if let executor {
            return Deleter(
                policyCatalog: TestDeletionPolicyCatalog(allowedRoots: allowedRoots),
                executor: executor
            )
        }
        return Deleter(policyCatalog: TestDeletionPolicyCatalog(allowedRoots: allowedRoots))
    }

    /// 带真实身份的条目：模拟扫描阶段记录了身份。
    private func makeItem(
        path: String, size: Int64,
        recordIdentity: Bool = true
    ) -> CleanableItem {
        CleanableItem(
            path: path,
            displayName: "Test",
            size: size,
            category: .developerCaches,
            fileIdentity: recordIdentity ? try? identityProvider.identity(at: path) : nil
        )
    }

    @Test("Deleter verifies file is gone after deletion")
    func verifiesAfterDelete() throws {
        let dir = createTempDir()
        defer { cleanupPath(dir) }
        let path = createTempFile(in: dir)

        let item = makeItem(path: path, size: 1024)
        let report = makeDeleter(allowedRoots: [dir]).delete(
            items: [item], module: .developerCaches,
            dryRun: false, useTrash: false
        )

        #expect(report.successCount == 1)
        #expect(report.failureCount == 0)
        #expect(report.deletedItems.first?.verified == true)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test("Deleter reports notFound for missing files")
    func reportsNotFound() {
        let item = makeItem(
            path: "/tmp/nonexistent-\(UUID().uuidString)/file.txt",
            size: 500,
            recordIdentity: false
        )
        let report = makeDeleter(allowedRoots: ["/tmp"]).delete(
            items: [item], module: .developerCaches,
            dryRun: false, useTrash: false
        )

        #expect(report.failureCount == 1)
        #expect(report.successCount == 0)
        #expect(report.failedItems.first?.reason == .notFound)
    }

    @Test("Dry run does not delete files")
    func dryRunPreservesFiles() {
        let dir = createTempDir()
        defer { cleanupPath(dir) }
        let path = createTempFile(in: dir)

        let item = makeItem(path: path, size: 1024)
        let report = makeDeleter(allowedRoots: [dir]).delete(
            items: [item], module: .developerCaches,
            dryRun: true, useTrash: false
        )

        #expect(report.successCount == 1)
        #expect(report.expectedSize == 1024)
        #expect(report.actualFreed == 0)
        #expect(report.totalFreed == 0)
        #expect(report.deletedItems.first?.verified == false)
        #expect(report.deletedItems.first?.movedToTrash == false)
        #expect(FileManager.default.fileExists(atPath: path))
    }

    @Test("Report tracks expected vs actual size")
    func tracksExpectedVsActual() {
        let dir = createTempDir()
        defer { cleanupPath(dir) }
        let path = createTempFile(in: dir, size: 2048)
        let allocated = allocatedBytes(at: path)

        let item = makeItem(path: path, size: 2048)
        let report = makeDeleter(allowedRoots: [dir]).delete(
            items: [item], module: .developerCaches,
            dryRun: false, useTrash: false
        )

        #expect(report.expectedSize == 2048)
        #expect(report.actualFreed == allocated)
        #expect(report.discrepancy == 2048 - allocated)
    }

    @Test("Failed items do not enter report expected size")
    func failedItemsDoNotEnterExpectedSize() {
        let dir = createTempDir()
        defer { cleanupPath(dir) }
        let path = createTempFile(in: dir, size: 1024)
        let allocated = allocatedBytes(at: path)

        let goodItem = makeItem(path: path, size: 1024)
        let badItem = makeItem(
            path: "/tmp/nonexistent-\(UUID().uuidString)",
            size: 2048,
            recordIdentity: false
        )
        let report = makeDeleter(allowedRoots: [dir, "/tmp"]).delete(
            items: [goodItem, badItem], module: .developerCaches,
            dryRun: false, useTrash: false
        )

        #expect(report.expectedSize == 1024)
        #expect(report.actualFreed == allocated)
        #expect(report.discrepancy == 1024 - allocated)
    }

    @Test("Progress callback is called for each item")
    func progressCallback() {
        let items = (0..<3).map { i in
            makeItem(path: "/tmp/fake-\(i)", size: 100, recordIdentity: false)
        }

        let progressBox = ProgressBox()
        let sendableProgress: @Sendable (String, Int, Int) -> Void = { name, current, total in
            progressBox.record(name: name, current: current, total: total)
        }
        _ = makeDeleter(allowedRoots: ["/tmp"]).delete(
            items: items, module: .developerCaches,
            dryRun: true, useTrash: false,
            onProgress: sendableProgress
        )

        let calls = progressBox.calls
        #expect(calls.count == 3)
        #expect(calls[0].1 == 1)
        #expect(calls[2].1 == 3)
        #expect(calls[0].2 == 3)
    }

    @Test("身份缺失的目标被拒绝执行")
    func rejectsMissingIdentity() {
        let dir = createTempDir()
        defer { cleanupPath(dir) }
        let path = createTempFile(in: dir)

        let item = makeItem(path: path, size: 1024, recordIdentity: false)
        let report = makeDeleter(allowedRoots: [dir]).delete(
            items: [item], module: .developerCaches,
            dryRun: false, useTrash: false
        )

        #expect(report.successCount == 0)
        #expect(report.failureCount == 1)
        #expect(report.failedItems.first?.reason == .identityUnavailable)
        #expect(FileManager.default.fileExists(atPath: path))
    }

    @Test("扫描后 inode 变化的目标被拒绝")
    func rejectsChangedIdentity() {
        let dir = createTempDir()
        defer { cleanupPath(dir) }
        let path = createTempFile(in: dir)

        // 模拟扫描时记录的身份与当前不同（inode 已被替换）
        let stale = FileIdentity(device: 999_999, inode: 42, kind: .regularFile)
        let item = CleanableItem(
            path: path, displayName: "Stale", size: 1024,
            category: .developerCaches, fileIdentity: stale
        )
        let report = makeDeleter(allowedRoots: [dir]).delete(
            items: [item], module: .developerCaches,
            dryRun: false, useTrash: false
        )

        #expect(report.successCount == 0)
        #expect(report.failureCount == 1)
        #expect(report.failedItems.first?.reason == .identityChanged)
        #expect(FileManager.default.fileExists(atPath: path))
    }

    @Test("符号链接目标被拒绝")
    func rejectsSymlink() throws {
        let dir = createTempDir()
        defer { cleanupPath(dir) }
        let target = createTempFile(in: dir, name: "target.txt")
        let link = (dir as NSString).appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(
            atPath: link, withDestinationPath: target
        )

        let identity = try identityProvider.identity(at: link)
        let item = CleanableItem(
            path: link, displayName: "Link", size: 1024,
            category: .developerCaches, fileIdentity: identity
        )
        let report = makeDeleter(allowedRoots: [dir]).delete(
            items: [item], module: .developerCaches,
            dryRun: false, useTrash: false
        )

        #expect(report.successCount == 0)
        #expect(report.failureCount == 1)
        #expect(report.failedItems.first?.reason == .unsafeTarget)
        // 链接与目标都必须还在
        #expect(FileManager.default.fileExists(atPath: link))
        #expect(FileManager.default.fileExists(atPath: target))
    }

    @Test("超出允许根目录的目标被拒绝")
    func rejectsOutsideAllowedRoots() {
        let dir = createTempDir()
        defer { cleanupPath(dir) }
        let outside = createTempDir()
        defer { cleanupPath(outside) }
        let path = createTempFile(in: outside)

        let item = makeItem(path: path, size: 1024)
        // 只允许 dir，不允许 outside
        let report = makeDeleter(allowedRoots: [dir]).delete(
            items: [item], module: .developerCaches,
            dryRun: false, useTrash: false
        )

        #expect(report.successCount == 0)
        #expect(report.failureCount == 1)
        #expect(report.failedItems.first?.reason == .unsafeTarget)
        #expect(FileManager.default.fileExists(atPath: path))
    }

    @Test("dry-run 也执行安全校验并报告拒绝")
    func dryRunValidatesToo() {
        let item = makeItem(path: "/tmp/fake-\(UUID().uuidString)", size: 100, recordIdentity: false)
        let report = makeDeleter(allowedRoots: ["/tmp"]).delete(
            items: [item], module: .developerCaches,
            dryRun: true, useTrash: false
        )
        #expect(report.successCount == 0)
        #expect(report.failureCount == 1)
    }

    @Test("Deleter 拒绝危险最终组件且不触碰目标")
    func invalidFinalComponentFailsBeforeTargetOperations() throws {
        let dir = createTempDir()
        defer { cleanupPath(dir) }
        let filePath = createTempFile(in: dir, name: "preserved.txt")
        let identity = try identityProvider.identity(at: filePath)
        let provider = RecordingFileIdentityProvider(wrapping: identityProvider)
        let item = CleanableItem(
            path: filePath + "/",
            displayName: "Invalid final component",
            size: 1024,
            category: .developerCaches,
            fileIdentity: identity
        )
        let deleter = Deleter(
            policyCatalog: TestDeletionPolicyCatalog(allowedRoots: [dir]),
            identityProvider: provider
        )

        let report = deleter.delete(
            items: [item],
            module: .developerCaches,
            dryRun: false,
            useTrash: false
        )

        #expect(report.successCount == 0)
        #expect(report.failureCount == 1)
        #expect(report.deletedItems.isEmpty)
        let failure = try #require(report.failedItems.first)
        #expect(failure.reason == .unsafeTarget)
        #expect(failure.error == "目标路径的最终组件不安全")
        #expect(provider.existsCallCount == 0)
        #expect(provider.canonicalParentCallCount == 0)
        #expect(provider.identityCallCount == 0)
        #expect(FileManager.default.fileExists(atPath: filePath))
    }
}

/// 线程安全的进度记录盒。
final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [(String, Int, Int)] = []

    func record(name: String, current: Int, total: Int) {
        lock.lock()
        storage.append((name, current, total))
        lock.unlock()
    }

    var calls: [(String, Int, Int)] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

@Suite("FailedItem Classification Tests")
struct FailedItemClassificationTests {

    @Test("Classifies permission errors")
    func classifiesPermission() {
        let item = FailedItem(path: "/test", error: "Operation not permitted")
        #expect(item.reason == .permissionDenied)

        let item2 = FailedItem(path: "/test", error: "Permission denied")
        #expect(item2.reason == .permissionDenied)
    }

    @Test("Classifies file-in-use errors")
    func classifiesInUse() {
        let item = FailedItem(path: "/test", error: "Resource busy")
        #expect(item.reason == .fileInUse)
    }

    @Test("Classifies not-found errors")
    func classifiesNotFound() {
        let item = FailedItem(path: "/test", error: "No such file or directory")
        #expect(item.reason == .notFound)
    }

    @Test("Unknown errors classified as unknown")
    func classifiesUnknown() {
        let item = FailedItem(path: "/test", error: "Something weird happened")
        #expect(item.reason == .unknown)
    }

    @Test("FailureReason has localized descriptions")
    func localizedDescriptions() {
        for reason in [
            FailureReason.permissionDenied, .fileInUse, .notFound, .diskFull,
            .unsafeTarget, .identityChanged, .identityUnavailable,
            .contentModified, .stagingFailed, .recoveryRequired, .appNotRemoved, .unknown,
        ] {
            #expect(!reason.localizedDescription.isEmpty)
        }
    }
}

@Suite("CleanupReport Tests")
struct CleanupReportTests {

    @Test("Report computes totals from deleted items")
    func computesTotals() {
        let report = CleanupReport(
            module: .developerCaches,
            deletedItems: [
                .permanentlyRemoved(path: "/a", expectedSize: 100, verified: true),
                .permanentlyRemoved(path: "/b", expectedSize: 200, verified: true),
            ]
        )
        #expect(report.totalFreed == 300)
        #expect(report.expectedSize == 300)
    }

    @Test("Explicit zero actual freed is preserved")
    func explicitZeroActualFreedIsPreserved() {
        let report = CleanupReport(
            module: .applicationCaches,
            deletedItems: [.movedToTrash(path: "/a", expectedSize: 100, verified: true)],
            expectedSize: 100,
            actualFreed: 0
        )

        #expect(report.expectedSize == 100)
        #expect(report.actualFreed == 0)
        #expect(report.trashedSize == 100)
        #expect(report.totalFreed == 0)
    }

    @Test("Preview does not pretend bytes were freed")
    func previewDoesNotPretendBytesWereFreed() {
        let item = CleanedItem.previewed(path: "/a", expectedSize: 100)

        #expect(item.expectedSize == 100)
        #expect(item.actualFreed == 0)
        #expect(item.movedToTrash == false)
        #expect(item.verified == false)
    }

    @Test("Permanent removal counts bytes only when verified")
    func permanentRemovalRequiresVerification() {
        let verified = CleanedItem.permanentlyRemoved(
            path: "/verified", expectedSize: 100, verified: true
        )
        let unverified = CleanedItem.permanentlyRemoved(
            path: "/unverified", expectedSize: 200, verified: false
        )

        #expect(verified.actualFreed == 100)
        #expect(verified.movedToTrash == false)
        #expect(unverified.actualFreed == 0)
        #expect(unverified.movedToTrash == false)
    }

    @Test("Moving to trash never counts bytes as actually freed")
    func movingToTrashNeverCountsActualFreed() {
        let verified = CleanedItem.movedToTrash(
            path: "/verified", expectedSize: 100, verified: true
        )
        let unverified = CleanedItem.movedToTrash(
            path: "/unverified", expectedSize: 200, verified: false
        )
        let report = CleanupReport(module: .applicationCaches, deletedItems: [verified, unverified])

        #expect(verified.actualFreed == 0)
        #expect(verified.movedToTrash)
        #expect(unverified.actualFreed == 0)
        #expect(report.trashedSize == 100)
    }

    @Test("Nil overrides derive expected and actual from successful items")
    func nilOverridesDeriveFromItems() {
        let report = CleanupReport(
            module: .applicationCaches,
            deletedItems: [
                .previewed(path: "/preview", expectedSize: 100),
                .permanentlyRemoved(path: "/removed", expectedSize: 200, verified: true),
                .movedToTrash(path: "/trash", expectedSize: 300, verified: true),
            ],
            failedItems: [
                FailedItem(path: "/failed", error: "failed", reason: .unknown, expectedSize: 400),
            ]
        )

        #expect(report.expectedSize == 600)
        #expect(report.actualFreed == 200)
        #expect(report.trashedSize == 300)
        #expect(report.discrepancy == 100)
    }

    @Test("hasPermissionFailures detects permission errors")
    func detectsPermissions() {
        let report = CleanupReport(
            module: .developerCaches,
            failedItems: [
                FailedItem(path: "/x", error: "denied", reason: .permissionDenied),
            ]
        )
        #expect(report.hasPermissionFailures)
    }

    @Test("No permission failures when only other errors")
    func noPermissionFailures() {
        let report = CleanupReport(
            module: .developerCaches,
            failedItems: [
                FailedItem(path: "/x", error: "busy", reason: .fileInUse),
            ]
        )
        #expect(!report.hasPermissionFailures)
    }
}

/// 可脚本化身份提供者：前 successCalls 次 identity 返回 first，之后返回 second，
/// 用于模拟「校验通过后、真正删除前目标被替换」的竞态。
final class FlipFlopIdentityProvider: FileIdentityProviding, @unchecked Sendable {
    private let posix = POSIXFileIdentityProvider()
    private let first: FileIdentity
    private let second: FileIdentity
    private(set) var identityCalls = 0

    init(first: FileIdentity, second: FileIdentity) {
        self.first = first
        self.second = second
    }

    func exists(at path: String) -> Bool { posix.exists(at: path) }

    func identity(at path: String) throws -> FileIdentity {
        identityCalls += 1
        return identityCalls <= 1 ? first : second
    }

    func canonicalParent(of path: String) throws -> String {
        try posix.canonicalParent(of: path)
    }

    func resolvedPath(_ path: String) -> String {
        posix.resolvedPath(path)
    }
}

final class RecordingSecureDeletionExecutor: SecureDeletionExecuting, @unchecked Sendable {
    struct Invocation: Sendable {
        let target: DeletionGuard.ValidatedTarget
        let expectedSize: Int64
        let expectedFingerprint: DeletionContentFingerprint?
        let mode: SecureDeletionMode
    }

    private let lock = NSLock()
    private var storedInvocations: [Invocation] = []
    private var storedResults: [SecureDeletionResult]
    private let onExecute: (@Sendable (Invocation) -> Void)?

    init(
        results: [SecureDeletionResult] = [],
        onExecute: (@Sendable (Invocation) -> Void)? = nil
    ) {
        self.storedResults = results
        self.onExecute = onExecute
    }

    var invocations: [Invocation] {
        lock.lock()
        defer { lock.unlock() }
        return storedInvocations
    }

    func execute(
        target: DeletionGuard.ValidatedTarget,
        expectedSize: Int64,
        expectedFingerprint: DeletionContentFingerprint?,
        mode: SecureDeletionMode
    ) -> SecureDeletionResult {
        let invocation = Invocation(
            target: target,
            expectedSize: expectedSize,
            expectedFingerprint: expectedFingerprint,
            mode: mode
        )
        let scripted: SecureDeletionResult? = {
            lock.lock()
            defer { lock.unlock() }
            storedInvocations.append(invocation)
            return storedResults.isEmpty ? nil : storedResults.removeFirst()
        }()
        onExecute?(invocation)
        if let scripted { return scripted }
        switch mode {
        case .permanent:
            return .cleaned(.permanentlyRemoved(
                path: target.canonicalPath,
                expectedSize: expectedSize,
                verified: true
            ))
        case .trash:
            return .cleaned(.movedToTrash(
                path: target.canonicalPath,
                expectedSize: expectedSize,
                verified: true
            ))
        }
    }
}

extension DeleterTests {
    @Test("non-dry 每项只调用一次 guard 和一次 executor，并精确传递指纹")
    func nonDryRunValidatesAndExecutesOnceWithExactFingerprint() throws {
        let dir = createTempDir()
        defer { cleanupPath(dir) }
        let filePath = createTempFile(in: dir)

        let scanned = try POSIXFileIdentityProvider().identity(at: filePath)
        let replaced = FileIdentity(device: scanned.device, inode: scanned.inode + 1, kind: scanned.kind)
        let provider = FlipFlopIdentityProvider(first: scanned, second: replaced)
        let executor = RecordingSecureDeletionExecutor()
        let deleter = Deleter(
            policyCatalog: TestDeletionPolicyCatalog(allowedRoots: [dir]),
            identityProvider: provider,
            executor: executor
        )
        let item = CleanableItem(
            path: filePath, displayName: "t", size: 1024,
            category: .largeFiles,
            fileIdentity: scanned,
            recordedModificationNanoseconds: 123_456,
            recordedContentSize: 789
        )

        let report = deleter.delete(items: [item], module: .largeFiles, dryRun: false, useTrash: false)

        #expect(report.successCount == 1)
        #expect(report.failedItems.isEmpty)
        #expect(provider.identityCalls == 1)
        let invocation = try #require(executor.invocations.first)
        #expect(executor.invocations.count == 1)
        #expect(invocation.target.identity == scanned)
        #expect(invocation.target.canonicalPath == (
            (try identityProvider.canonicalParent(of: filePath) as NSString)
                .appendingPathComponent((filePath as NSString).lastPathComponent)
        ))
        #expect(invocation.expectedSize == 1024)
        #expect(invocation.expectedFingerprint == DeletionContentFingerprint(
            modificationNanoseconds: 123_456,
            logicalSize: 789
        ))
        if case .permanent = invocation.mode {
            // expected
        } else {
            Issue.record("应使用 permanent 模式")
        }
        #expect(FileManager.default.fileExists(atPath: filePath), "fake executor 不应修改磁盘")
    }

    @Test("dry-run 只运行一次 guard 且不调用 executor")
    func dryRunValidatesOnceWithoutExecuting() throws {
        let dir = createTempDir()
        defer { cleanupPath(dir) }
        let filePath = createTempFile(in: dir)
        let scanned = try POSIXFileIdentityProvider().identity(at: filePath)
        let replaced = FileIdentity(device: scanned.device, inode: scanned.inode + 1, kind: scanned.kind)
        let provider = FlipFlopIdentityProvider(first: scanned, second: replaced)
        let executor = RecordingSecureDeletionExecutor()
        let deleter = Deleter(
            policyCatalog: TestDeletionPolicyCatalog(allowedRoots: [dir]),
            identityProvider: provider,
            executor: executor
        )
        let item = CleanableItem(
            path: filePath,
            displayName: "dry",
            size: 1024,
            category: .developerCaches,
            fileIdentity: scanned
        )

        let report = deleter.delete(
            items: [item],
            module: .developerCaches,
            dryRun: true,
            useTrash: true
        )

        #expect(report.successCount == 1)
        #expect(report.expectedSize == 1024)
        #expect(provider.identityCalls == 1)
        #expect(executor.invocations.isEmpty)
        #expect(FileManager.default.fileExists(atPath: filePath))
    }

    @Test("non-enforcing 模块不向 executor 传递内容指纹")
    func nonEnforcingModulePassesNilFingerprint() throws {
        let dir = createTempDir()
        defer { cleanupPath(dir) }
        let filePath = createTempFile(in: dir)
        let scanned = try identityProvider.identity(at: filePath)
        let executor = RecordingSecureDeletionExecutor()
        let item = CleanableItem(
            path: filePath,
            displayName: "cache",
            size: 1024,
            category: .developerCaches,
            fileIdentity: scanned,
            recordedModificationNanoseconds: 123,
            recordedContentSize: 1024
        )

        _ = makeDeleter(allowedRoots: [dir], executor: executor).delete(
            items: [item],
            module: .developerCaches,
            dryRun: false,
            useTrash: true
        )

        let invocation = try #require(executor.invocations.first)
        #expect(invocation.expectedFingerprint == nil)
        if case .trash = invocation.mode {
            // expected
        } else {
            Issue.record("应使用 trash 模式")
        }
    }

    @Test("enforcing 模块只有完整扫描指纹才传给 executor")
    func enforcingModuleWithPartialFingerprintPassesNil() throws {
        let dir = createTempDir()
        defer { cleanupPath(dir) }
        let filePath = createTempFile(in: dir)
        let scanned = try identityProvider.identity(at: filePath)
        let executor = RecordingSecureDeletionExecutor()
        let item = CleanableItem(
            path: filePath,
            displayName: "large",
            size: 1024,
            category: .largeFiles,
            fileIdentity: scanned,
            recordedModificationNanoseconds: 123,
            recordedContentSize: nil
        )

        _ = makeDeleter(allowedRoots: [dir], executor: executor).delete(
            items: [item], module: .largeFiles, dryRun: false, useTrash: false
        )

        #expect(executor.invocations.first?.expectedFingerprint == nil)
    }

    @Test("dry-run 仍拒绝 enforcing 模块的内容漂移且不调用 executor")
    func dryRunContentDriftFailsWithoutExecuting() throws {
        let dir = createTempDir()
        defer { cleanupPath(dir) }
        let filePath = createTempFile(in: dir, size: 1024)
        let item = CleanableItem(
            path: filePath,
            displayName: "large",
            size: 1024,
            category: .largeFiles
        ).recordingIdentity(via: identityProvider)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: filePath))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(count: 1))
        try handle.close()
        let executor = RecordingSecureDeletionExecutor()

        let report = makeDeleter(allowedRoots: [dir], executor: executor).delete(
            items: [item], module: .largeFiles, dryRun: true, useTrash: false
        )

        #expect(report.successCount == 0)
        #expect(report.failedItems.first?.reason == .contentModified)
        #expect(executor.invocations.isEmpty)
        #expect(FileManager.default.fileExists(atPath: filePath))
    }

    @Test("executor trash 成功只计入已验证的预计与废纸篓字节")
    func executorTrashSuccessUsesReturnedFacts() throws {
        let dir = createTempDir()
        defer { cleanupPath(dir) }
        let filePath = createTempFile(in: dir, size: 2048)
        let item = makeItem(path: filePath, size: 2048)
        let executor = RecordingSecureDeletionExecutor(results: [
            .cleaned(.movedToTrash(path: filePath, expectedSize: 2048, verified: true)),
        ])

        let report = makeDeleter(allowedRoots: [dir], executor: executor).delete(
            items: [item], module: .developerCaches, dryRun: false, useTrash: true
        )

        #expect(report.expectedSize == 2048)
        #expect(report.trashedSize == 2048)
        #expect(report.actualFreed == 0)
        #expect(executor.invocations.count == 1)
        #expect(FileManager.default.fileExists(atPath: filePath))
    }

    @Test("executor permanent 未验证结果不计入 actualFreed")
    func executorPermanentResultControlsActualFreed() throws {
        let dir = createTempDir()
        defer { cleanupPath(dir) }
        let filePath = createTempFile(in: dir, size: 2048)
        let item = makeItem(path: filePath, size: 2048)
        let executor = RecordingSecureDeletionExecutor(results: [
            .cleaned(.permanentlyRemoved(path: filePath, expectedSize: 2048, verified: false)),
        ])

        let report = makeDeleter(allowedRoots: [dir], executor: executor).delete(
            items: [item], module: .developerCaches, dryRun: false, useTrash: false
        )

        #expect(report.expectedSize == 2048)
        #expect(report.actualFreed == 0)
        #expect(report.trashedSize == 0)
        #expect(executor.invocations.count == 1)
    }

    @Test("guard 失败不调用 executor 且不计入 expectedSize")
    func guardFailureNeverExecutes() {
        let executor = RecordingSecureDeletionExecutor()
        let missingPath = "/tmp/nonexistent-\(UUID().uuidString)/missing"
        let item = makeItem(path: missingPath, size: 4096, recordIdentity: false)

        let report = makeDeleter(allowedRoots: ["/tmp"], executor: executor).delete(
            items: [item], module: .developerCaches, dryRun: false, useTrash: false
        )

        #expect(report.successCount == 0)
        #expect(report.failureCount == 1)
        #expect(report.expectedSize == 0)
        #expect(executor.invocations.isEmpty)
    }

    @Test("executor recoveryRequired 的 reason 与 recoveryPath 原样透传")
    func executorRecoveryFailurePassesThrough() throws {
        let dir = createTempDir()
        defer { cleanupPath(dir) }
        let filePath = createTempFile(in: dir)
        let item = makeItem(path: filePath, size: 1024)
        let recoveryPath = (dir as NSString).appendingPathComponent("recovery-bundle")
        let scripted = FailedItem(
            path: filePath,
            error: "rollback requires recovery",
            reason: .recoveryRequired,
            expectedSize: 1024,
            recoveryPath: recoveryPath
        )
        let executor = RecordingSecureDeletionExecutor(results: [.failed(scripted)])

        let report = makeDeleter(allowedRoots: [dir], executor: executor).delete(
            items: [item], module: .developerCaches, dryRun: false, useTrash: false
        )

        let failure = try #require(report.failedItems.first)
        #expect(report.successCount == 0)
        #expect(report.expectedSize == 0)
        #expect(failure.reason == .recoveryRequired)
        #expect(failure.error == "rollback requires recovery")
        #expect(failure.recoveryPath == recoveryPath)
    }

    @Test("item.path 经符号链接父目录时，删除落在规范化路径上")
    func deletesViaCanonicalPath() throws {
        let dir = createTempDir()
        defer { cleanupPath(dir) }
        let realDir = (dir as NSString).appendingPathComponent("real")
        try FileManager.default.createDirectory(atPath: realDir, withIntermediateDirectories: true)
        let filePath = createTempFile(in: realDir, name: "cache.bin")
        let alias = (dir as NSString).appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: realDir)

        // item.path 含符号链接父目录组件；身份按同一文件对象记录
        let aliasedPath = (alias as NSString).appendingPathComponent("cache.bin")
        let item = makeItem(path: aliasedPath, size: 1024)
        let report = makeDeleter(allowedRoots: [realDir]).delete(
            items: [item], module: .developerCaches,
            dryRun: false, useTrash: false
        )

        #expect(report.successCount == 1)
        #expect(report.failedItems.isEmpty)
        // 真实文件已被删除（删除落在规范化路径上）
        #expect(!FileManager.default.fileExists(atPath: filePath))
        // 符号链接父目录本身必须保留，未被误删
        var st = stat()
        #expect(lstat(alias, &st) == 0, "符号链接父目录不得被删除")
        #expect((st.st_mode & S_IFMT) == S_IFLNK)
    }

    @Test("large-files：扫描后内容漂移的目标被拒绝删除")
    func largeFileContentDriftRejected() throws {
        let dir = createTempDir()
        defer { cleanupPath(dir) }
        let path = createTempFile(in: dir, name: "big.bin", size: 1024)

        // 模拟扫描：记录身份与内容指纹（mtime + size）
        let item = CleanableItem(
            path: path, displayName: "Big", size: 1024, category: .largeFiles
        ).recordingIdentity(via: identityProvider)
        #expect(item.recordedModificationNanoseconds != nil)
        #expect(item.recordedContentSize == 1024)

        // 扫描后原地修改内容：inode 不变，但 size/mtime 已漂移
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.seekToEnd()
        handle.write(Data(count: 512))
        try handle.close()

        let report = makeDeleter(allowedRoots: [dir]).delete(
            items: [item], module: .largeFiles,
            dryRun: false, useTrash: false
        )

        #expect(report.successCount == 0)
        #expect(report.failureCount == 1)
        #expect(report.failedItems.first?.reason == .contentModified)
        #expect(FileManager.default.fileExists(atPath: path), "内容漂移时不得删除目标")
    }

    @Test("large-files：内容未漂移时正常删除")
    func largeFileWithoutDriftDeleted() throws {
        let dir = createTempDir()
        defer { cleanupPath(dir) }
        let path = createTempFile(in: dir, name: "big.bin", size: 2048)

        let item = CleanableItem(
            path: path, displayName: "Big", size: 2048, category: .largeFiles
        ).recordingIdentity(via: identityProvider)

        let report = makeDeleter(allowedRoots: [dir]).delete(
            items: [item], module: .largeFiles,
            dryRun: false, useTrash: false
        )

        #expect(report.successCount == 1)
        #expect(report.failedItems.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test("非 large-files 模块：内容合法变化不触发漂移拒删")
    func otherModulesIgnoreContentDrift() throws {
        let dir = createTempDir()
        defer { cleanupPath(dir) }
        let path = createTempFile(in: dir, name: "cache.bin", size: 1024)

        // 缓存类条目同样记录了指纹，但策略未开启强制漂移检测
        let item = CleanableItem(
            path: path, displayName: "Cache", size: 1024, category: .developerCaches
        ).recordingIdentity(via: identityProvider)

        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.seekToEnd()
        handle.write(Data(count: 512))
        try handle.close()

        let report = makeDeleter(allowedRoots: [dir]).delete(
            items: [item], module: .developerCaches,
            dryRun: false, useTrash: false
        )

        #expect(report.successCount == 1)
        #expect(report.failedItems.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: path))
    }
}
