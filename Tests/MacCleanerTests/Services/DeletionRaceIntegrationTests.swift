import Darwin
import Foundation
import Testing
@testable import MacCleanerCore

@Suite("Deletion race integration")
struct DeletionRaceIntegrationTests {
    @Test("执行初始校验后同名替换不会被报告为 cleaned")
    func replacementAfterInitialCheckRemainsExactAndFailsClosed() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("deletion-race-integration-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: root) }

        let targetURL = root.appendingPathComponent("target.bin")
        let escapedAURL = root.appendingPathComponent("escaped-a.bin")
        let aData = Data("original-a".utf8)
        let bData = Data("replacement-b".utf8)
        try aData.write(to: targetURL)
        let identityProvider = POSIXFileIdentityProvider()
        let identityA = try identityProvider.identity(at: targetURL.path)
        let replacementIdentity = LockedRaceBox<FileIdentity?>(nil)
        let arrangementError = LockedRaceBox<String?>(nil)

        let executor = SecureDeletionExecutor(hooks: SecureDeletionHooks(
            afterInitialIdentityCheck: {
                do {
                    try FileManager.default.moveItem(at: targetURL, to: escapedAURL)
                    try bData.write(to: targetURL)
                    replacementIdentity.value = try identityProvider.identity(at: targetURL.path)
                } catch {
                    arrangementError.value = error.localizedDescription
                }
            }
        ))
        let deleter = Deleter(
            policyCatalog: TestDeletionPolicyCatalog(allowedRoots: [root.path]),
            executor: executor
        )
        let item = CleanableItem(
            path: targetURL.path,
            displayName: "target",
            size: Int64(aData.count),
            category: .developerCaches,
            fileIdentity: identityA
        )

        let report = deleter.delete(
            items: [item],
            module: .developerCaches,
            dryRun: false,
            useTrash: false
        )

        #expect(arrangementError.value == nil)
        let identityB = try #require(replacementIdentity.value)
        #expect(report.successCount == 0)
        #expect(report.failureCount == 1)
        #expect(report.failedItems.first?.reason == .identityChanged)
        #expect(try Data(contentsOf: targetURL) == bData)
        #expect(try identityProvider.identity(at: targetURL.path) == identityB)
        #expect(try Data(contentsOf: escapedAURL) == aData)
        #expect(try identityProvider.identity(at: escapedAURL.path) == identityA)
    }
}

private final class LockedRaceBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        storage = value
    }

    var value: Value {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            storage = newValue
            lock.unlock()
        }
    }
}
