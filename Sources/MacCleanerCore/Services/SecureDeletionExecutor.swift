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

public protocol SecureDeletionExecuting: Sendable {
    func execute(
        target: DeletionGuard.ValidatedTarget,
        expectedSize: Int64,
        expectedFingerprint: DeletionContentFingerprint?,
        mode: SecureDeletionMode
    ) -> SecureDeletionResult
}

struct SecureDeletionHooks: Sendable {
    var afterInitialIdentityCheck: (@Sendable () -> Void)? = nil
    var afterStagingBeforeIdentityCheck: (@Sendable () -> Void)? = nil
    var afterChildIdentityBeforeIsolation: (@Sendable (String) -> Void)? = nil
    var afterChildDirectoryIdentityBeforeRemoval: (@Sendable (String) -> Void)? = nil
    var afterIsolatedEntryBoundBeforeRemoval:
        (@Sendable (Int32, String, FileIdentity) -> Void)? = nil
    var afterStageCreatedBeforeOpen: (@Sendable (String) -> Void)? = nil
    var beforeTrashStageBindingCheck: (@Sendable (String) -> Void)? = nil
    var beforeStageCleanupBindingCheck: (@Sendable (String) -> Void)? = nil
}

public struct SecureDeletionExecutor: SecureDeletionExecuting, Sendable {
    private static let stagePrefix = ".mac-cleaner-stage-"
    private static let quarantinePrefix = ".mac-cleaner-delete-"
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

        let createdStage: CreatedDirectory
        do {
            createdStage = try createPrivateDirectory(
                parentFD: parentFD,
                prefix: Self.stagePrefix
            )
        } catch {
            return failed(
                target: target,
                expectedSize: expectedSize,
                error: error,
                defaultReason: .stagingFailed
            )
        }

        let stageName = createdStage.name
        hooks.afterStageCreatedBeforeOpen?(stageName)

        let stageFD: Int32
        do {
            stageFD = try openBoundDirectory(
                parentFD: parentFD,
                directory: createdStage
            )
        } catch {
            var diagnostics = Self.describe(error)
            appendStageCleanupDiagnostic(
                parentFD: parentFD,
                stage: createdStage,
                stageFD: nil,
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
        let stage = BoundDirectory(
            name: createdStage.name,
            identity: createdStage.identity,
            fd: stageFD
        )

        do {
            let manifest = InterruptedCleanupManifest(
                originalPath: target.canonicalPath,
                createdAt: Date(),
                pid: Int32(ProcessInfo.processInfo.processIdentifier)
            )
            try fileSystem.createRegularFile(
                parentFD: stageFD,
                name: InterruptedCleanupManifest.fileName,
                contents: try manifest.encoded()
            )
        } catch {
            var diagnostics = Self.describe(error)
            appendStageCleanupDiagnostic(
                parentFD: parentFD,
                stage: createdStage,
                stageFD: stageFD,
                diagnostics: &diagnostics
            )
            return failed(
                target: target,
                expectedSize: expectedSize,
                message: diagnostics,
                reason: reason(for: error, default: .stagingFailed)
            )
        }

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
                stage: createdStage,
                stageFD: stageFD,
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
                    stage: stage,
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
                        stage: stage,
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
                stage: stage,
                message: Self.describe(error),
                reason: reason(for: error)
            )
        }

        var measuredFreed: Int64 = 0
        switch mode {
        case .permanent:
            do {
                measuredFreed = try permanentlyDelete(
                    stageFD: stageFD,
                    name: target.finalComponent,
                    expectedIdentity: target.identity
                )
            } catch let recovery as RecoveryBundleRequired {
                return publishRecoveryBundle(
                    recovery,
                    target: target,
                    expectedSize: expectedSize,
                    parentFD: parentFD,
                    stage: stage
                )
            } catch {
                return rollback(
                    target: target,
                    expectedSize: expectedSize,
                    parentFD: parentFD,
                    stageFD: stageFD,
                    stage: stage,
                    message: Self.describe(error),
                    reason: reason(for: error)
                )
            }
        case .trash:
            let stagedURL = URL(fileURLWithPath: target.canonicalParentPath, isDirectory: true)
                .appendingPathComponent(stageName, isDirectory: true)
                .appendingPathComponent(target.finalComponent)
            do {
                hooks.beforeTrashStageBindingCheck?(stageName)
                try verifyBoundDirectory(parentFD: parentFD, directory: stage)
                try trashItem(stagedURL)
                try verifyBoundDirectory(parentFD: parentFD, directory: stage)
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
                    stage: stage,
                    message: Self.describe(error),
                    reason: reason(for: error, default: .stagingFailed)
                )
            }

            var ignoredDiagnostics = ""
            appendStageCleanupDiagnostic(
                parentFD: parentFD,
                stage: createdStage,
                stageFD: stageFD,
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
            stage: createdStage,
            stageFD: stageFD,
            diagnostics: &ignoredDiagnostics
        )
        return .cleaned(.permanentlyRemoved(
            path: target.canonicalPath,
            expectedSize: expectedSize,
            verified: true,
            measuredFreed: measuredFreed
        ))
    }

    private func createPrivateDirectory(
        parentFD: Int32,
        prefix: String
    ) throws -> CreatedDirectory {
        var lastCollision: Error?
        for _ in 0..<Self.maximumStageAttempts {
            let name = prefix + UUID().uuidString
            do {
                try fileSystem.createDirectory(parentFD: parentFD, name: name, mode: 0o700)
                let identity = try fileSystem.identity(parentFD: parentFD, name: name)
                guard identity.kind == .directory else {
                    throw SecureDeletionStateError.identityChanged
                }
                return CreatedDirectory(name: name, identity: identity)
            } catch let error as SecureDeletionFileSystemError where error.code == EEXIST {
                lastCollision = error
            }
        }
        throw lastCollision ?? SecureDeletionFileSystemError(
            operation: "mkdirat",
            path: prefix + "<uuid>",
            code: EEXIST
        )
    }

    private func openBoundDirectory(
        parentFD: Int32,
        directory: CreatedDirectory
    ) throws -> Int32 {
        let fd = try fileSystem.openDirectory(parentFD: parentFD, name: directory.name)
        do {
            guard try fileSystem.identity(directoryFD: fd) == directory.identity,
                  try fileSystem.identity(parentFD: parentFD, name: directory.name)
                    == directory.identity else {
                throw SecureDeletionStateError.identityChanged
            }
            return fd
        } catch {
            fileSystem.close(fd)
            throw error
        }
    }

    private func verifyBoundDirectory(
        parentFD: Int32,
        directory: BoundDirectory
    ) throws {
        guard try fileSystem.identity(parentFD: parentFD, name: directory.name)
                == directory.identity,
              try fileSystem.identity(directoryFD: directory.fd) == directory.identity else {
            throw SecureDeletionStateError.identityChanged
        }
    }

    private func permanentlyDelete(
        stageFD: Int32,
        name: String,
        expectedIdentity: FileIdentity
    ) throws -> Int64 {
        let quarantine = try createBoundDirectory(
            parentFD: stageFD,
            prefix: Self.quarantinePrefix
        )
        defer { fileSystem.close(quarantine.fd) }

        var isolatedRootName: String?
        let freed: Int64
        do {
            let rootName = try isolate(
                parentFD: stageFD,
                name: name,
                expectedIdentity: expectedIdentity,
                quarantineFD: quarantine.fd,
                invokeChildHook: false
            )
            isolatedRootName = rootName
            freed = try deleteIsolated(
                quarantineFD: quarantine.fd,
                quarantineName: rootName,
                originalName: name,
                expectedIdentity: expectedIdentity,
                isRoot: true
            )
            isolatedRootName = nil
            try removeBoundDirectory(parentFD: stageFD, directory: quarantine)
        } catch {
            if var recovery = error as? RecoveryBundleRequired {
                if let isolatedRootName {
                    recovery.entries.append(RecoveryEntry(
                        name: isolatedRootName,
                        identity: expectedIdentity
                    ))
                }
                recovery.quarantine = CreatedDirectory(
                    name: quarantine.name,
                    identity: quarantine.identity
                )
                throw recovery
            }

            if let isolatedRootName {
                do {
                    try restoreIsolatedEntry(
                        quarantineFD: quarantine.fd,
                        quarantineName: isolatedRootName,
                        parentFD: stageFD,
                        originalName: name,
                        expectedIdentity: expectedIdentity
                    )
                } catch let restoreError {
                    throw RecoveryBundleRequired(
                        cause: error,
                        restoreError: restoreError,
                        entries: [RecoveryEntry(
                            name: isolatedRootName,
                            identity: expectedIdentity
                        )],
                        quarantine: CreatedDirectory(
                            name: quarantine.name,
                            identity: quarantine.identity
                        )
                    )
                }
            }
            try removeBoundDirectory(parentFD: stageFD, directory: quarantine)
            throw error
        }
        return freed
    }

    /// Moves every entry out of the directory controlled by the target into a
    /// separate, held quarantine directory before deleting it. A process that
    /// only retained the target directory fd can still add an old-name entry,
    /// but cannot exchange the quarantined final name that is actually unlinked.
    private func recursivelyDeleteChildren(
        directoryFD: Int32,
        quarantineFD: Int32
    ) throws -> Int64 {
        var freed: Int64 = 0
        for childName in try fileSystem.childNames(directoryFD: directoryFD) {
            let childIdentity = try fileSystem.identity(parentFD: directoryFD, name: childName)
            let quarantineName = try isolate(
                parentFD: directoryFD,
                name: childName,
                expectedIdentity: childIdentity,
                quarantineFD: quarantineFD,
                invokeChildHook: true
            )
            do {
                freed += try deleteIsolated(
                    quarantineFD: quarantineFD,
                    quarantineName: quarantineName,
                    originalName: childName,
                    expectedIdentity: childIdentity,
                    isRoot: false
                )
            } catch {
                if var recovery = error as? RecoveryBundleRequired {
                    recovery.entries.append(RecoveryEntry(
                        name: quarantineName,
                        identity: childIdentity
                    ))
                    throw recovery
                }

                let originalRestoreError: Error?
                do {
                    try restoreIsolatedEntry(
                        quarantineFD: quarantineFD,
                        quarantineName: quarantineName,
                        parentFD: directoryFD,
                        originalName: childName,
                        expectedIdentity: childIdentity
                    )
                    originalRestoreError = nil
                } catch let restoreError {
                    originalRestoreError = restoreError
                }

                guard let restoreError = originalRestoreError else { throw error }
                throw RecoveryBundleRequired(
                    cause: error,
                    restoreError: restoreError,
                    entries: [RecoveryEntry(name: quarantineName, identity: childIdentity)],
                    quarantine: nil
                )
            }
        }
        return freed
    }

    private func isolate(
        parentFD: Int32,
        name: String,
        expectedIdentity: FileIdentity,
        quarantineFD: Int32,
        invokeChildHook: Bool
    ) throws -> String {
        guard try fileSystem.identity(parentFD: parentFD, name: name) == expectedIdentity else {
            throw SecureDeletionStateError.identityChanged
        }
        if invokeChildHook {
            hooks.afterChildIdentityBeforeIsolation?(name)
        }

        var lastCollision: Error?
        for _ in 0..<Self.maximumStageAttempts {
            let quarantineName = Self.quarantinePrefix + UUID().uuidString
            do {
                try fileSystem.rename(
                    fromParentFD: parentFD,
                    fromName: name,
                    toParentFD: quarantineFD,
                    toName: quarantineName
                )
            } catch let error as SecureDeletionFileSystemError where error.code == EEXIST {
                lastCollision = error
                continue
            }

            do {
                guard try fileSystem.identity(
                    parentFD: quarantineFD,
                    name: quarantineName
                ) == expectedIdentity else {
                    throw SecureDeletionStateError.identityChanged
                }
                return quarantineName
            } catch {
                let restoreError: Error?
                do {
                    try restoreIsolatedEntry(
                        quarantineFD: quarantineFD,
                        quarantineName: quarantineName,
                        parentFD: parentFD,
                        originalName: name,
                        expectedIdentity: expectedIdentity
                    )
                    restoreError = nil
                } catch let error {
                    restoreError = error
                }
                guard let restoreError else { throw error }
                throw RecoveryBundleRequired(
                    cause: error,
                    restoreError: restoreError,
                    entries: [RecoveryEntry(name: quarantineName, identity: expectedIdentity)],
                    quarantine: nil
                )
            }
        }
        throw lastCollision ?? SecureDeletionFileSystemError(
            operation: "renameatx_np",
            path: Self.quarantinePrefix + "<uuid>",
            code: EEXIST
        )
    }

    private func deleteIsolated(
        quarantineFD: Int32,
        quarantineName: String,
        originalName: String,
        expectedIdentity: FileIdentity,
        isRoot: Bool
    ) throws -> Int64 {
        let currentIdentity = try fileSystem.identity(
            parentFD: quarantineFD,
            name: quarantineName
        )
        guard currentIdentity == expectedIdentity else {
            throw SecureDeletionStateError.identityChanged
        }

        if currentIdentity.kind == .directory {
            let directoryFD = try fileSystem.openDirectory(
                parentFD: quarantineFD,
                name: quarantineName
            )
            defer { fileSystem.close(directoryFD) }
            guard try fileSystem.identity(directoryFD: directoryFD) == currentIdentity else {
                throw SecureDeletionStateError.identityChanged
            }
            let childFreed = try recursivelyDeleteChildren(
                directoryFD: directoryFD,
                quarantineFD: quarantineFD
            )
            guard try fileSystem.identity(
                parentFD: quarantineFD,
                name: quarantineName
            ) == currentIdentity else {
                throw SecureDeletionStateError.identityChanged
            }
            if !isRoot {
                hooks.afterChildDirectoryIdentityBeforeRemoval?(originalName)
            }
            hooks.afterIsolatedEntryBoundBeforeRemoval?(
                quarantineFD,
                quarantineName,
                currentIdentity
            )
            guard try fileSystem.identity(
                parentFD: quarantineFD,
                name: quarantineName
            ) == currentIdentity else {
                throw SecureDeletionStateError.identityChanged
            }
            let directoryBytes = try fileSystem.allocatedBytes(fd: directoryFD)
            try fileSystem.unlink(
                parentFD: quarantineFD,
                name: quarantineName,
                removeDirectory: true
            )
            // This postcondition only prevents a later same-UID quarantine
            // exchange from being reported verified. It cannot undo damage to
            // a replacement exchanged after the final identity check.
            try verifyRemovedDirectoryFD(directoryFD)
            return childFreed + directoryBytes
        } else {
            let entryFD = try fileSystem.openEntry(
                parentFD: quarantineFD,
                name: quarantineName,
                kind: currentIdentity.kind
            )
            defer { fileSystem.close(entryFD) }
            guard try fileSystem.identity(directoryFD: entryFD) == currentIdentity else {
                throw SecureDeletionStateError.identityChanged
            }
            let linkCountBeforeRemoval = try fileSystem.linkCount(fd: entryFD)
            let fileBytes = currentIdentity.kind == .regularFile && linkCountBeforeRemoval == 1
                ? try fileSystem.allocatedBytes(fd: entryFD)
                : 0
            hooks.afterIsolatedEntryBoundBeforeRemoval?(
                quarantineFD,
                quarantineName,
                currentIdentity
            )
            guard try fileSystem.identity(
                parentFD: quarantineFD,
                name: quarantineName
            ) == currentIdentity else {
                throw SecureDeletionStateError.identityChanged
            }
            try fileSystem.unlink(
                parentFD: quarantineFD,
                name: quarantineName,
                removeDirectory: false
            )
            let linkCountAfterRemoval = try fileSystem.linkCount(fd: entryFD)
            // As above, this is a fail-closed postcondition, not an
            // inode-conditional unlink primitive.
            guard linkCountBeforeRemoval > linkCountAfterRemoval,
                  linkCountBeforeRemoval - linkCountAfterRemoval == 1 else {
                throw SecureDeletionStateError.identityChanged
            }
            return fileBytes
        }
    }

    private func verifyRemovedDirectoryFD(_ directoryFD: Int32) throws {
        let probeName = Self.quarantinePrefix + "probe-" + UUID().uuidString
        do {
            try fileSystem.createDirectory(parentFD: directoryFD, name: probeName, mode: 0o700)
            try? fileSystem.unlink(
                parentFD: directoryFD,
                name: probeName,
                removeDirectory: true
            )
            throw SecureDeletionStateError.identityChanged
        } catch let error as SecureDeletionFileSystemError where error.code == ENOENT {
            // On macOS, mutation through an fd of a removed directory fails ENOENT.
        }
    }

    private func restoreIsolatedEntry(
        quarantineFD: Int32,
        quarantineName: String,
        parentFD: Int32,
        originalName: String,
        expectedIdentity: FileIdentity
    ) throws {
        guard try fileSystem.identity(
            parentFD: quarantineFD,
            name: quarantineName
        ) == expectedIdentity else {
            throw SecureDeletionStateError.identityChanged
        }
        try fileSystem.rename(
            fromParentFD: quarantineFD,
            fromName: quarantineName,
            toParentFD: parentFD,
            toName: originalName
        )
        guard try fileSystem.identity(parentFD: parentFD, name: originalName)
                == expectedIdentity else {
            throw SecureDeletionStateError.identityChanged
        }
    }

    private func createBoundDirectory(
        parentFD: Int32,
        prefix: String
    ) throws -> BoundDirectory {
        let created = try createPrivateDirectory(parentFD: parentFD, prefix: prefix)
        do {
            let fd = try openBoundDirectory(parentFD: parentFD, directory: created)
            return BoundDirectory(name: created.name, identity: created.identity, fd: fd)
        } catch {
            try? removeCreatedDirectory(
                parentFD: parentFD,
                name: created.name,
                expectedIdentity: created.identity
            )
            throw error
        }
    }

    private func removeCreatedDirectory(
        parentFD: Int32,
        name: String,
        expectedIdentity: FileIdentity
    ) throws {
        guard try fileSystem.identity(parentFD: parentFD, name: name) == expectedIdentity else {
            throw SecureDeletionStateError.identityChanged
        }
        try fileSystem.unlink(parentFD: parentFD, name: name, removeDirectory: true)
    }

    private func removeBoundDirectory(parentFD: Int32, directory: BoundDirectory) throws {
        guard try fileSystem.identity(parentFD: parentFD, name: directory.name) == directory.identity,
              try fileSystem.identity(directoryFD: directory.fd) == directory.identity else {
            throw SecureDeletionStateError.identityChanged
        }
        try fileSystem.unlink(parentFD: parentFD, name: directory.name, removeDirectory: true)
    }

    private func publishRecoveryBundle(
        _ recovery: RecoveryBundleRequired,
        target: DeletionGuard.ValidatedTarget,
        expectedSize: Int64,
        parentFD: Int32,
        stage: BoundDirectory
    ) -> SecureDeletionResult {
        guard let quarantine = recovery.quarantine else {
            return failed(
                target: target,
                expectedSize: expectedSize,
                message: "恢复 quarantine 缺少绑定信息：\(Self.describe(recovery.restoreError))",
                reason: .recoveryRequired
            )
        }

        let recoveryPath = (target.canonicalParentPath as NSString)
            .appendingPathComponent(stage.name)
            .appending("/\(quarantine.name)")
        do {
            try verifyBoundDirectory(parentFD: parentFD, directory: stage)
            let quarantineFD = try openBoundDirectory(
                parentFD: stage.fd,
                directory: quarantine
            )
            defer { fileSystem.close(quarantineFD) }
            for entry in recovery.entries {
                guard try fileSystem.identity(parentFD: quarantineFD, name: entry.name)
                        == entry.identity else {
                    throw SecureDeletionStateError.identityChanged
                }
            }
            try verifyBoundDirectory(
                parentFD: stage.fd,
                directory: BoundDirectory(
                    name: quarantine.name,
                    identity: quarantine.identity,
                    fd: quarantineFD
                )
            )
            try verifyBoundDirectory(parentFD: parentFD, directory: stage)
        } catch {
            return failed(
                target: target,
                expectedSize: expectedSize,
                message: "quarantine recovery bundle 无法精确验证：\(Self.describe(error))",
                reason: .recoveryRequired
            )
        }

        let entries = recovery.entries.map(\.name).joined(separator: ", ")
        return failed(
            target: target,
            expectedSize: expectedSize,
            message: "\(Self.describe(recovery.cause))；对象无法恢复到可见 parent：\(Self.describe(recovery.restoreError))；恢复 bundle 项：\(entries)",
            reason: .recoveryRequired,
            recoveryPath: recoveryPath
        )
    }

    private func rollback(
        target: DeletionGuard.ValidatedTarget,
        expectedSize: Int64,
        parentFD: Int32,
        stageFD: Int32,
        stage: BoundDirectory,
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
                stage: CreatedDirectory(name: stage.name, identity: stage.identity),
                stageFD: stageFD,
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
                .appendingPathComponent(stage.name)
                .appending("/\(target.finalComponent)")
            do {
                try verifyBoundDirectory(parentFD: parentFD, directory: stage)
                let recoveryIdentity = try fileSystem.identity(
                    parentFD: stageFD,
                    name: target.finalComponent
                )
                guard recoveryIdentity == target.identity else {
                    return failed(
                        target: target,
                        expectedSize: expectedSize,
                        message: "\(message)；自动回滚失败且隔离路径身份不再匹配原目标：\(Self.describe(rollbackError))",
                        reason: .recoveryRequired
                    )
                }
            } catch let verificationError as SecureDeletionFileSystemError
                where verificationError.code == ENOENT {
                var diagnostics = "\(message)；自动回滚失败：\(Self.describe(rollbackError))"
                appendStageCleanupDiagnostic(
                    parentFD: parentFD,
                    stage: CreatedDirectory(name: stage.name, identity: stage.identity),
                    stageFD: stageFD,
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

    private func removeManifest(stageFD: Int32) {
        do {
            try fileSystem.unlink(
                parentFD: stageFD,
                name: InterruptedCleanupManifest.fileName,
                removeDirectory: false
            )
        } catch let error as SecureDeletionFileSystemError where error.code == ENOENT {
            return
        } catch {
            return
        }
    }

    private func appendStageCleanupDiagnostic(
        parentFD: Int32,
        stage: CreatedDirectory,
        stageFD: Int32?,
        diagnostics: inout String
    ) {
        hooks.beforeStageCleanupBindingCheck?(stage.name)
        do {
            guard try fileSystem.identity(parentFD: parentFD, name: stage.name)
                    == stage.identity else {
                throw SecureDeletionStateError.identityChanged
            }
            if let stageFD {
                guard try fileSystem.identity(directoryFD: stageFD) == stage.identity else {
                    throw SecureDeletionStateError.identityChanged
                }
                removeManifest(stageFD: stageFD)
            }
            try fileSystem.unlink(parentFD: parentFD, name: stage.name, removeDirectory: true)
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

private struct BoundDirectory {
    let name: String
    let identity: FileIdentity
    let fd: Int32
}

private struct CreatedDirectory {
    let name: String
    let identity: FileIdentity
}

private struct RecoveryEntry {
    let name: String
    let identity: FileIdentity
}

private struct RecoveryBundleRequired: Error {
    let cause: Error
    let restoreError: Error
    var entries: [RecoveryEntry]
    var quarantine: CreatedDirectory?
}
