import Foundation
@testable import MacCleanerCore

/// 记录 DeletionGuard 目标操作的线程安全测试代理。
final class RecordingFileIdentityProvider: FileIdentityProviding, @unchecked Sendable {
    private let underlying: any FileIdentityProviding
    private let lock = NSLock()
    private var existsCalls = 0
    private var canonicalParentCalls = 0
    private var identityCalls = 0

    init(wrapping underlying: any FileIdentityProviding) {
        self.underlying = underlying
    }

    func exists(at path: String) -> Bool {
        lock.lock()
        existsCalls += 1
        lock.unlock()
        return underlying.exists(at: path)
    }

    func identity(at path: String) throws -> FileIdentity {
        lock.lock()
        identityCalls += 1
        lock.unlock()
        return try underlying.identity(at: path)
    }

    func canonicalParent(of path: String) throws -> String {
        lock.lock()
        canonicalParentCalls += 1
        lock.unlock()
        return try underlying.canonicalParent(of: path)
    }

    func resolvedPath(_ path: String) -> String {
        underlying.resolvedPath(path)
    }

    func resetTargetOperationCounts() {
        lock.lock()
        existsCalls = 0
        canonicalParentCalls = 0
        identityCalls = 0
        lock.unlock()
    }

    var existsCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return existsCalls
    }

    var canonicalParentCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return canonicalParentCalls
    }

    var identityCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return identityCalls
    }
}
