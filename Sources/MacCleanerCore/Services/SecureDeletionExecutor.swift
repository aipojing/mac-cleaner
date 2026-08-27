import Darwin
import Foundation

public enum SecureDeletionMode: Sendable {
    case permanent
    case trash
}

public enum SecureDeletionResult: Sendable {
    case cleaned(CleanedItem)
    case failed(FailedItem)
}

struct SecureDeletionHooks: Sendable {
    var afterInitialIdentityCheck: (@Sendable () -> Void)? = nil
    var afterStagingBeforeIdentityCheck: (@Sendable () -> Void)? = nil
}

public struct SecureDeletionExecutor: Sendable {
    private static let stagePrefix = ".mac-cleaner-stage-"
    private static let maximumStageAttempts = 8

    private let fileSystem: any SecureDeletionFileSystem
    private let hooks: SecureDeletionHooks
    private let trashItem: @Sendable (URL) throws -> Void

    public init() {
        self.fileSystem = POSIXSecureDeletionFileSystem()
        self.hooks = SecureDeletionHooks()
        self.trashItem = { url in try Self.defaultTrashItem(url) }
    }

    init(
        fileSystem: any SecureDeletionFileSystem = POSIXSecureDeletionFileSystem(),
        hooks: SecureDeletionHooks = SecureDeletionHooks(),
        trashItem: @escaping @Sendable (URL) throws -> Void = {
            url in try SecureDeletionExecutor.defaultTrashItem(url)
        }
    ) {
        self.fileSystem = fileSystem
        self.hooks = hooks
        self.trashItem = trashItem
    }

    public func execute(
        target: DeletionGuard.ValidatedTarget,
        expectedSize: Int64,
        expectedFingerprint: DeletionContentFingerprint?,
        mode: SecureDeletionMode
    ) -> SecureDeletionResult {
        let parentFD: Int32
        do {
            parentFD = try fileSystem.openDirectory(path: target.canonicalParentPath)
        } catch {
            return failed(target: target, expectedSize: expectedSize, error: error)
        }
        defer { fileSystem.close(parentFD) }

        do {
            let initialIdentity = try fileSystem.identity(
                parentFD: parentFD,
                name: target.finalComponent
            )
            guard initialIdentity == target.identity else {
                return failed(
                    target: target,
                    expectedSize: expectedSize,
                    message: "目标身份在执行前发生变化",
                    reason: .identityChanged
                )
            }
            guard initialIdentity.kind != .symbolicLink else {
                return failed(
                    target: target,
                    expectedSize: expectedSize,
                    message: "目标是符号链接，已拒绝执行",
                    reason: .unsafeTarget
                )
            }
            if let expectedFingerprint {
                let initialFingerprint = try fileSystem.fingerprint(
                    parentFD: parentFD,
                    name: target.finalComponent
                )
                guard initialFingerprint == expectedFingerprint else {
                    return failed(
                        target: target,
                        expectedSize: expectedSize,
                        message: "目标内容在执行前发生变化",
                        reason: .contentModified
                    )
                }
            }
        } catch {
            return failed(target: target, expectedSize: expectedSize, error: error)
        }

        hooks.afterInitialIdentityCheck?()

        let stageName: String
        do {
            stageName = try createStage(parentFD: parentFD)
        } catch {
            return failed(
                target: target,
                expectedSize: expectedSize,
                error: error,
                defaultReason: .stagingFailed
            )
        }

        let stageFD: Int32
        do {
            stageFD = try fileSystem.openDirectory(parentFD: parentFD, name: stageName)
        } catch {
            var diagnostics = Self.describe(error)
            appendStageCleanupDiagnostic(
                parentFD: parentFD,
                stageName: stageName,
                diagnostics: &diagnostics
            )
            return failed(
                target: target,
                expectedSize: expectedSize,
                message: diagnostics,
                reason: reason(for: error, default: .stagingFailed)
            )
        }
        defer { fileSystem.close(stageFD) }

        do {
            try fileSystem.rename(
                fromParentFD: parentFD,
                fromName: target.finalComponent,
                toParentFD: stageFD,
                toName: target.finalComponent
            )
        } catch {
            var diagnostics = Self.describe(error)
            appendStageCleanupDiagnostic(
                parentFD: parentFD,
                stageName: stageName,
                diagnostics: &diagnostics
            )
            return failed(
                target: target,
                expectedSize: expectedSize,
                message: diagnostics,
                reason: reason(for: error, default: .stagingFailed)
            )
        }

        hooks.afterStagingBeforeIdentityCheck?()

        do {
            let stagedIdentity = try fileSystem.identity(
                parentFD: stageFD,
                name: target.finalComponent
            )
            guard stagedIdentity == target.identity else {
                return rollback(
                    target: target,
                    expectedSize: expectedSize,
                    parentFD: parentFD,
                    stageFD: stageFD,
                    stageName: stageName,
                    message: "隔离后的目标身份与扫描快照不一致",
                    reason: .identityChanged
                )
            }
            if let expectedFingerprint {
                let stagedFingerprint = try fileSystem.fingerprint(
                    parentFD: stageFD,
                    name: target.finalComponent
                )
                guard stagedFingerprint == expectedFingerprint else {
                    return rollback(
                        target: target,
                        expectedSize: expectedSize,
                        parentFD: parentFD,
                        stageFD: stageFD,
                        stageName: stageName,
                        message: "隔离后的目标内容与扫描快照不一致",
                        reason: .contentModified
                    )
                }
            }
        } catch {
            return rollback(
                target: target,
                expectedSize: expectedSize,
                parentFD: parentFD,
                stageFD: stageFD,
                stageName: stageName,
                message: Self.describe(error),
                reason: reason(for: error)
            )
        }

        switch mode {
        case .permanent:
            do {
                try permanentlyDelete(
                    parentFD: stageFD,
                    name: target.finalComponent,
                    expectedIdentity: target.identity
                )
            } catch {
                return rollback(
                    target: target,
                    expectedSize: expectedSize,
                    parentFD: parentFD,
                    stageFD: stageFD,
                    stageName: stageName,
                    message: Self.describe(error),
                    reason: reason(for: error)
                )
            }
        case .trash:
            let stagedURL = URL(fileURLWithPath: target.canonicalParentPath, isDirectory: true)
                .appendingPathComponent(stageName, isDirectory: true)
                .appendingPathComponent(target.finalComponent)
            do {
                try trashItem(stagedURL)
                do {
                    _ = try fileSystem.identity(
                        parentFD: stageFD,
                        name: target.finalComponent
                    )
                    throw SecureDeletionStateError.trashDidNotRemoveItem
                } catch let error as SecureDeletionFileSystemError where error.code == ENOENT {
                    // The handler succeeded and the staged entry is no longer reachable.
                }
            } catch {
                return rollback(
                    target: target,
                    expectedSize: expectedSize,
                    parentFD: parentFD,
                    stageFD: stageFD,
                    stageName: stageName,
                    message: Self.describe(error),
                    reason: reason(for: error, default: .stagingFailed)
                )
            }

            var ignoredDiagnostics = ""
            appendStageCleanupDiagnostic(
                parentFD: parentFD,
                stageName: stageName,
                diagnostics: &ignoredDiagnostics
            )
            return .cleaned(.movedToTrash(
                path: target.canonicalPath,
                expectedSize: expectedSize,
                verified: true
            ))
        }

        var ignoredDiagnostics = ""
        appendStageCleanupDiagnostic(
            parentFD: parentFD,
            stageName: stageName,
            diagnostics: &ignoredDiagnostics
        )
        return .cleaned(.permanentlyRemoved(
            path: target.canonicalPath,
            expectedSize: expectedSize,
            verified: true
        ))
    }

    private func createStage(parentFD: Int32) throws -> String {
        var lastCollision: Error?
        for _ in 0..<Self.maximumStageAttempts {
            let name = Self.stagePrefix + UUID().uuidString
            do {
                try fileSystem.createDirectory(parentFD: parentFD, name: name, mode: 0o700)
                return name
            } catch let error as SecureDeletionFileSystemError where error.code == EEXIST {
                lastCollision = error
            }
        }
        throw lastCollision ?? SecureDeletionFileSystemError(
            operation: "mkdirat",
            path: Self.stagePrefix + "<uuid>",
            code: EEXIST
        )
    }

    private func permanentlyDelete(
        parentFD: Int32,
        name: String,
        expectedIdentity: FileIdentity
    ) throws {
        let currentIdentity = try fileSystem.identity(parentFD: parentFD, name: name)
        guard currentIdentity == expectedIdentity else {
            throw SecureDeletionStateError.identityChanged
        }

        if currentIdentity.kind == .directory {
            let directoryFD = try fileSystem.openDirectory(parentFD: parentFD, name: name)
            defer { fileSystem.close(directoryFD) }
            guard try fileSystem.identity(directoryFD: directoryFD) == currentIdentity else {
                throw SecureDeletionStateError.identityChanged
            }
            try recursivelyDeleteChildren(directoryFD: directoryFD)
            guard try fileSystem.identity(parentFD: parentFD, name: name) == currentIdentity else {
                throw SecureDeletionStateError.identityChanged
            }
            try fileSystem.unlink(parentFD: parentFD, name: name, removeDirectory: true)
        } else {
            try fileSystem.unlink(parentFD: parentFD, name: name, removeDirectory: false)
        }
    }

    private func recursivelyDeleteChildren(directoryFD: Int32) throws {
        for childName in try fileSystem.childNames(directoryFD: directoryFD) {
            let childIdentity = try fileSystem.identity(parentFD: directoryFD, name: childName)
            if childIdentity.kind == .directory {
                let childFD = try fileSystem.openDirectory(parentFD: directoryFD, name: childName)
                defer { fileSystem.close(childFD) }
                guard try fileSystem.identity(directoryFD: childFD) == childIdentity else {
                    throw SecureDeletionStateError.identityChanged
                }
                try recursivelyDeleteChildren(directoryFD: childFD)
                guard try fileSystem.identity(parentFD: directoryFD, name: childName) == childIdentity else {
                    throw SecureDeletionStateError.identityChanged
                }
                try fileSystem.unlink(
                    parentFD: directoryFD,
                    name: childName,
                    removeDirectory: true
                )
            } else {
                try fileSystem.unlink(
                    parentFD: directoryFD,
                    name: childName,
                    removeDirectory: false
                )
            }
        }
    }

    private func rollback(
        target: DeletionGuard.ValidatedTarget,
        expectedSize: Int64,
        parentFD: Int32,
        stageFD: Int32,
        stageName: String,
        message: String,
        reason failureReason: FailureReason
    ) -> SecureDeletionResult {
        do {
            try fileSystem.rename(
                fromParentFD: stageFD,
                fromName: target.finalComponent,
                toParentFD: parentFD,
                toName: target.finalComponent
            )
            var diagnostics = message
            appendStageCleanupDiagnostic(
                parentFD: parentFD,
                stageName: stageName,
                diagnostics: &diagnostics
            )
            return failed(
                target: target,
                expectedSize: expectedSize,
                message: diagnostics,
                reason: failureReason
            )
        } catch let rollbackError {
            let recoveryPath = (target.canonicalParentPath as NSString)
                .appendingPathComponent(stageName)
                .appending("/\(target.finalComponent)")
            do {
                _ = try fileSystem.identity(
                    parentFD: stageFD,
                    name: target.finalComponent
                )
            } catch let verificationError as SecureDeletionFileSystemError
                where verificationError.code == ENOENT {
                var diagnostics = "\(message)；自动回滚失败：\(Self.describe(rollbackError))"
                appendStageCleanupDiagnostic(
                    parentFD: parentFD,
                    stageName: stageName,
                    diagnostics: &diagnostics
                )
                return failed(
                    target: target,
                    expectedSize: expectedSize,
                    message: diagnostics,
                    reason: failureReason
                )
            } catch {
                return failed(
                    target: target,
                    expectedSize: expectedSize,
                    message: "\(message)；自动回滚失败且无法确认隔离对象：\(Self.describe(error))",
                    reason: .recoveryRequired
                )
            }
            return failed(
                target: target,
                expectedSize: expectedSize,
                message: "\(message)；自动回滚失败：\(Self.describe(rollbackError))",
                reason: .recoveryRequired,
                recoveryPath: recoveryPath
            )
        }
    }

    private func appendStageCleanupDiagnostic(
        parentFD: Int32,
        stageName: String,
        diagnostics: inout String
    ) {
        do {
            try fileSystem.unlink(parentFD: parentFD, name: stageName, removeDirectory: true)
        } catch {
            if !diagnostics.isEmpty { diagnostics += "；" }
            diagnostics += "隔离目录清理失败：\(Self.describe(error))"
        }
    }

    private func failed(
        target: DeletionGuard.ValidatedTarget,
        expectedSize: Int64,
        error: Error,
        defaultReason: FailureReason = .unknown
    ) -> SecureDeletionResult {
        failed(
            target: target,
            expectedSize: expectedSize,
            message: Self.describe(error),
            reason: reason(for: error, default: defaultReason)
        )
    }

    private func failed(
        target: DeletionGuard.ValidatedTarget,
        expectedSize: Int64,
        message: String,
        reason: FailureReason,
        recoveryPath: String? = nil
    ) -> SecureDeletionResult {
        .failed(FailedItem(
            path: target.canonicalPath,
            error: message,
            reason: reason,
            expectedSize: expectedSize,
            recoveryPath: recoveryPath
        ))
    }

    private func reason(
        for error: Error,
        default defaultReason: FailureReason = .unknown
    ) -> FailureReason {
        if let stateError = error as? SecureDeletionStateError {
            switch stateError {
            case .identityChanged: return .identityChanged
            case .trashDidNotRemoveItem: return .stagingFailed
            }
        }
        guard let fileSystemError = error as? SecureDeletionFileSystemError else {
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain {
                switch nsError.code {
                case CocoaError.fileReadNoPermission.rawValue,
                     CocoaError.fileWriteNoPermission.rawValue:
                    return .permissionDenied
                case CocoaError.fileNoSuchFile.rawValue,
                     CocoaError.fileReadNoSuchFile.rawValue:
                    return .notFound
                case CocoaError.fileWriteOutOfSpace.rawValue:
                    return .diskFull
                default:
                    break
                }
            }
            return defaultReason
        }
        switch fileSystemError.code {
        case EACCES, EPERM: return .permissionDenied
        case ENOENT: return .notFound
        case ENOSPC, EDQUOT: return .diskFull
        case EBUSY: return .fileInUse
        default: return defaultReason
        }
    }

    private static func describe(_ error: Error) -> String {
        if let error = error as? SecureDeletionFileSystemError {
            return error.description
        }
        return error.localizedDescription
    }

    private static func defaultTrashItem(_ url: URL) throws {
        var resultingURL: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &resultingURL)
    }
}

private enum SecureDeletionStateError: Error {
    case identityChanged
    case trashDidNotRemoveItem
}
