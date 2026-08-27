import Darwin
import Foundation
import Testing
@testable import MacCleanerCore

@Suite("Secure deletion executor", .serialized)
struct SecureDeletionExecutorTests {
    @Test("permanent deletion removes only the staged regular file")
    func permanentlyDeletesRegularFile() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("cache.bin")
            #expect(FileManager.default.createFile(
                atPath: file.path,
                contents: Data("cache".utf8)
            ))
            let snapshot = try snapshot(of: file)

            let result = SecureDeletionExecutor().execute(
                target: snapshot.target,
                expectedSize: 5,
                expectedFingerprint: snapshot.fingerprint,
                mode: .permanent
            )

            guard case let .cleaned(item) = result else {
                Issue.record("expected permanent deletion to succeed")
                return
            }
            #expect(item.path == file.path)
            #expect(item.expectedSize == 5)
            #expect(item.actualFreed == 5)
            #expect(item.verified)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(stageNames(in: root).isEmpty)
        }
    }

    @Test("recursive deletion removes nested symlink without following it")
    func recursivelyDeletesDirectoryWithoutFollowingSymlinks() throws {
        try withFixture { root in
            let outside = root.appendingPathComponent("outside.txt")
            #expect(FileManager.default.createFile(
                atPath: outside.path,
                contents: Data("keep".utf8)
            ))
            let tree = root.appendingPathComponent("tree")
            let nested = tree.appendingPathComponent("nested")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            #expect(FileManager.default.createFile(
                atPath: nested.appendingPathComponent("inside.txt").path,
                contents: Data("delete".utf8)
            ))
            try FileManager.default.createSymbolicLink(
                atPath: tree.appendingPathComponent("outside-link").path,
                withDestinationPath: outside.path
            )
            let snapshot = try snapshot(of: tree)

            let result = SecureDeletionExecutor().execute(
                target: snapshot.target,
                expectedSize: 6,
                expectedFingerprint: snapshot.fingerprint,
                mode: .permanent
            )

            guard case .cleaned = result else {
                Issue.record("expected recursive deletion to succeed")
                return
            }
            #expect(!FileManager.default.fileExists(atPath: tree.path))
            #expect(try Data(contentsOf: outside) == Data("keep".utf8))
            #expect(stageNames(in: root).isEmpty)
        }
    }

    @Test("root symlink is rejected without touching the link or destination")
    func rejectsRootSymlink() throws {
        try withFixture { root in
            let outside = root.appendingPathComponent("outside.txt")
            #expect(FileManager.default.createFile(
                atPath: outside.path,
                contents: Data("keep".utf8)
            ))
            let link = root.appendingPathComponent("root-link")
            try FileManager.default.createSymbolicLink(
                atPath: link.path,
                withDestinationPath: outside.path
            )
            let snapshot = try snapshot(of: link)

            let result = SecureDeletionExecutor().execute(
                target: snapshot.target,
                expectedSize: 4,
                expectedFingerprint: snapshot.fingerprint,
                mode: .permanent
            )

            guard case let .failed(item) = result else {
                Issue.record("expected root symlink to be rejected")
                return
            }
            #expect(item.reason == .unsafeTarget)
            #expect(FileManager.default.fileExists(atPath: link.path))
            #expect(try Data(contentsOf: outside) == Data("keep".utf8))
            #expect(stageNames(in: root).isEmpty)
        }
    }

    @Test("stage names are unpredictable unique and exact 0700")
    func createsUniquePrivateStages() throws {
        try withFixture { root in
            let observations = LockedBox<[(String, mode_t)]>([])
            let hooks = SecureDeletionHooks(afterStagingBeforeIdentityCheck: {
                let names = stageNames(in: root)
                guard let name = names.only else {
                    Issue.record("expected exactly one active stage")
                    return
                }
                var status = stat()
                guard lstat(root.appendingPathComponent(name).path, &status) == 0 else {
                    Issue.record("could not stat active stage")
                    return
                }
                observations.withLock { $0.append((name, status.st_mode & mode_t(0o777))) }
            })
            let executor = SecureDeletionExecutor(hooks: hooks)

            for index in 0..<2 {
                let file = root.appendingPathComponent("target-\(index)")
                #expect(FileManager.default.createFile(atPath: file.path, contents: Data()))
                let item = try snapshot(of: file)
                guard case .cleaned = executor.execute(
                    target: item.target,
                    expectedSize: 0,
                    expectedFingerprint: item.fingerprint,
                    mode: .permanent
                ) else {
                    Issue.record("expected staged deletion to succeed")
                    return
                }
            }

            let values = observations.value
            #expect(values.count == 2)
            #expect(Set(values.map(\.0)).count == 2)
            #expect(values.allSatisfy { $0.0.hasPrefix(".mac-cleaner-stage-") })
            #expect(values.allSatisfy { !$0.0.contains("target-") })
            #expect(values.allSatisfy { $0.1 == mode_t(0o700) })
            #expect(stageNames(in: root).isEmpty)
        }
    }

    @Test("executor opens only canonical parent and closes every owned descriptor")
    func usesCanonicalParentAndClosesDescriptors() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("owned")
            #expect(FileManager.default.createFile(atPath: file.path, contents: Data()))
            let item = try snapshot(of: file)
            let tracking = TrackingSecureDeletionFileSystem()
            let misleadingTarget = DeletionGuard.ValidatedTarget(
                identity: item.target.identity,
                canonicalParentPath: item.target.canonicalParentPath,
                finalComponent: item.target.finalComponent,
                canonicalPath: "/DO-NOT-OPEN/owned"
            )
            let executor = SecureDeletionExecutor(fileSystem: tracking)

            guard case .cleaned = executor.execute(
                target: misleadingTarget,
                expectedSize: 0,
                expectedFingerprint: item.fingerprint,
                mode: .permanent
            ) else {
                Issue.record("expected deletion to succeed")
                return
            }

            #expect(tracking.absoluteOpenPaths == [root.path])
            #expect(tracking.openedFDs.sorted() == tracking.closedFDs.sorted())
            #expect(tracking.openedFDs.count == tracking.closedFDs.count)
            #expect(stageNames(in: root).isEmpty)
        }
    }

    @Test("identity change before initial check is rejected and replacement remains")
    func rejectsIdentityChangeBeforeInitialCheck() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("target")
            let preservedOriginal = root.appendingPathComponent("preserved-original")
            #expect(FileManager.default.createFile(
                atPath: file.path,
                contents: Data("original".utf8)
            ))
            let item = try snapshot(of: file)
            try FileManager.default.moveItem(at: file, to: preservedOriginal)
            #expect(FileManager.default.createFile(
                atPath: file.path,
                contents: Data("replacement".utf8)
            ))

            let result = SecureDeletionExecutor().execute(
                target: item.target,
                expectedSize: 8,
                expectedFingerprint: item.fingerprint,
                mode: .permanent
            )

            guard case let .failed(failure) = result else {
                Issue.record("expected identity change failure")
                return
            }
            #expect(failure.reason == .identityChanged)
            #expect(failure.recoveryPath == nil)
            #expect(try Data(contentsOf: file) == Data("replacement".utf8))
            #expect(try Data(contentsOf: preservedOriginal) == Data("original".utf8))
            #expect(stageNames(in: root).isEmpty)
        }
    }

    @Test("replacement after initial check is staged detected and rolled back")
    func rollsBackReplacementBetweenInitialCheckAndRename() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("target")
            let preservedOriginal = root.appendingPathComponent("preserved-original")
            #expect(FileManager.default.createFile(
                atPath: file.path,
                contents: Data("original".utf8)
            ))
            let item = try snapshot(of: file)
            let hooks = SecureDeletionHooks(afterInitialIdentityCheck: {
                do {
                    try FileManager.default.moveItem(at: file, to: preservedOriginal)
                    #expect(FileManager.default.createFile(
                        atPath: file.path,
                        contents: Data("replacement".utf8)
                    ))
                } catch {
                    Issue.record("race setup failed: \(error)")
                }
            })

            let result = SecureDeletionExecutor(hooks: hooks).execute(
                target: item.target,
                expectedSize: 8,
                expectedFingerprint: item.fingerprint,
                mode: .permanent
            )

            guard case let .failed(failure) = result else {
                Issue.record("expected post-stage identity failure")
                return
            }
            #expect(failure.reason == .identityChanged)
            #expect(failure.recoveryPath == nil)
            #expect(try Data(contentsOf: file) == Data("replacement".utf8))
            #expect(try Data(contentsOf: preservedOriginal) == Data("original".utf8))
            #expect(stageNames(in: root).isEmpty)
        }
    }

    @Test("new object at original name after rename is never deleted")
    func preservesNewOriginalNameAfterStaging() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("target")
            #expect(FileManager.default.createFile(
                atPath: file.path,
                contents: Data("staged".utf8)
            ))
            let item = try snapshot(of: file)
            let hooks = SecureDeletionHooks(afterStagingBeforeIdentityCheck: {
                #expect(FileManager.default.createFile(
                    atPath: file.path,
                    contents: Data("new-object".utf8)
                ))
            })

            let result = SecureDeletionExecutor(hooks: hooks).execute(
                target: item.target,
                expectedSize: 6,
                expectedFingerprint: item.fingerprint,
                mode: .permanent
            )

            guard case .cleaned = result else {
                Issue.record("expected staged original to be deleted")
                return
            }
            #expect(try Data(contentsOf: file) == Data("new-object".utf8))
            #expect(stageNames(in: root).isEmpty)
        }
    }

    @Test("same inode fingerprint drift after staging is rejected and rolled back")
    func rollsBackPostStageFingerprintDrift() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("target")
            #expect(FileManager.default.createFile(
                atPath: file.path,
                contents: Data("before".utf8)
            ))
            let item = try snapshot(of: file)
            let hooks = SecureDeletionHooks(afterStagingBeforeIdentityCheck: {
                guard let stageName = stageNames(in: root).only else {
                    Issue.record("missing active stage")
                    return
                }
                let stagedFile = root.appendingPathComponent(stageName)
                    .appendingPathComponent("target")
                do {
                    try overwritePreservingInode(stagedFile, contents: Data("changed-longer".utf8))
                } catch {
                    Issue.record("could not mutate staged file: \(error)")
                }
            })

            let result = SecureDeletionExecutor(hooks: hooks).execute(
                target: item.target,
                expectedSize: 6,
                expectedFingerprint: item.fingerprint,
                mode: .permanent
            )

            guard case let .failed(failure) = result else {
                Issue.record("expected fingerprint drift failure")
                return
            }
            #expect(failure.reason == .contentModified)
            #expect(failure.recoveryPath == nil)
            #expect(try snapshot(of: file).target.identity == item.target.identity)
            #expect(try Data(contentsOf: file) == Data("changed-longer".utf8))
            #expect(stageNames(in: root).isEmpty)
        }
    }

    @Test("exclusive rollback preserves placeholder and returns live recovery path")
    func rollbackDoesNotReplaceOccupiedOriginalName() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("target")
            #expect(FileManager.default.createFile(
                atPath: file.path,
                contents: Data("original".utf8)
            ))
            let item = try snapshot(of: file)
            let tracking = TrackingSecureDeletionFileSystem()
            let hooks = SecureDeletionHooks(afterStagingBeforeIdentityCheck: {
                guard let stageName = stageNames(in: root).only else {
                    Issue.record("missing active stage")
                    return
                }
                let stagedFile = root.appendingPathComponent(stageName)
                    .appendingPathComponent("target")
                do {
                    try overwritePreservingInode(stagedFile, contents: Data("changed".utf8))
                    #expect(FileManager.default.createFile(
                        atPath: file.path,
                        contents: Data("placeholder".utf8)
                    ))
                } catch {
                    Issue.record("could not arrange occupied rollback: \(error)")
                }
            })

            let result = SecureDeletionExecutor(
                fileSystem: tracking,
                hooks: hooks
            ).execute(
                target: item.target,
                expectedSize: 8,
                expectedFingerprint: item.fingerprint,
                mode: .permanent
            )

            guard case let .failed(failure) = result else {
                Issue.record("expected recovery-required failure")
                return
            }
            #expect(failure.reason == .recoveryRequired)
            let recoveryPath = try #require(failure.recoveryPath)
            #expect(FileManager.default.fileExists(atPath: recoveryPath))
            #expect(try Data(contentsOf: file) == Data("placeholder".utf8))
            #expect(try Data(contentsOf: URL(fileURLWithPath: recoveryPath)) == Data("changed".utf8))
            #expect(stageNames(in: root).count == 1)
            #expect(tracking.openedFDs.sorted() == tracking.closedFDs.sorted())
            #expect(tracking.openedFDs.count == tracking.closedFDs.count)
        }
    }

    @Test("trash receives only staged path and reports moved bytes without freed bytes")
    func trashUsesStagedPath() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("target")
            #expect(FileManager.default.createFile(
                atPath: file.path,
                contents: Data("trash".utf8)
            ))
            let item = try snapshot(of: file)
            let receivedURL = LockedBox<URL?>(nil)
            let executor = SecureDeletionExecutor(trashItem: { stagedURL in
                receivedURL.withLock { $0 = stagedURL }
                try FileManager.default.removeItem(at: stagedURL)
            })

            let result = executor.execute(
                target: item.target,
                expectedSize: 5,
                expectedFingerprint: item.fingerprint,
                mode: .trash
            )

            guard case let .cleaned(cleaned) = result else {
                Issue.record("expected trash operation to succeed")
                return
            }
            let stagedURL = try #require(receivedURL.value)
            #expect(stagedURL.deletingLastPathComponent().lastPathComponent
                .hasPrefix(".mac-cleaner-stage-"))
            #expect(stagedURL.lastPathComponent == "target")
            #expect(stagedURL.path != file.path)
            #expect(cleaned.path == file.path)
            #expect(cleaned.expectedSize == 5)
            #expect(cleaned.actualFreed == 0)
            #expect(cleaned.movedToTrash)
            #expect(cleaned.verified)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(stageNames(in: root).isEmpty)
        }
    }

    @Test("trash failure automatically restores original name and removes empty stage")
    func trashFailureRollsBack() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("target")
            #expect(FileManager.default.createFile(
                atPath: file.path,
                contents: Data("keep".utf8)
            ))
            let item = try snapshot(of: file)
            let called = LockedBox(false)
            let executor = SecureDeletionExecutor(trashItem: { _ in
                called.withLock { $0 = true }
                throw NSError(
                    domain: NSCocoaErrorDomain,
                    code: NSFileWriteNoPermissionError
                )
            })

            let result = executor.execute(
                target: item.target,
                expectedSize: 4,
                expectedFingerprint: item.fingerprint,
                mode: .trash
            )

            guard case let .failed(failure) = result else {
                Issue.record("expected failed trash operation")
                return
            }
            #expect(called.value)
            #expect(failure.reason == .permissionDenied)
            #expect(failure.recoveryPath == nil)
            #expect(try Data(contentsOf: file) == Data("keep".utf8))
            #expect(stageNames(in: root).isEmpty)
        }
    }

    @Test("trash handler success without removing staged entry is rejected and rolled back")
    func trashSuccessMustRemoveStagedEntry() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("target")
            #expect(FileManager.default.createFile(atPath: file.path, contents: Data()))
            let item = try snapshot(of: file)
            let called = LockedBox(false)
            let executor = SecureDeletionExecutor(trashItem: { _ in
                called.withLock { $0 = true }
            })

            let result = executor.execute(
                target: item.target,
                expectedSize: 0,
                expectedFingerprint: item.fingerprint,
                mode: .trash
            )

            guard case let .failed(failure) = result else {
                Issue.record("expected unverified trash failure")
                return
            }
            #expect(called.value)
            #expect(failure.reason == .stagingFailed)
            #expect(failure.recoveryPath == nil)
            #expect(FileManager.default.fileExists(atPath: file.path))
            #expect(stageNames(in: root).isEmpty)
        }
    }

    @Test("trash rollback conflict preserves placeholder and staged recovery object")
    func trashRollbackConflictRequiresRecovery() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("target")
            #expect(FileManager.default.createFile(
                atPath: file.path,
                contents: Data("staged".utf8)
            ))
            let item = try snapshot(of: file)
            let executor = SecureDeletionExecutor(trashItem: { _ in
                #expect(FileManager.default.createFile(
                    atPath: file.path,
                    contents: Data("placeholder".utf8)
                ))
                throw TestTrashError.failed
            })

            let result = executor.execute(
                target: item.target,
                expectedSize: 6,
                expectedFingerprint: item.fingerprint,
                mode: .trash
            )

            guard case let .failed(failure) = result else {
                Issue.record("expected trash recovery failure")
                return
            }
            #expect(failure.reason == .recoveryRequired)
            let recoveryPath = try #require(failure.recoveryPath)
            #expect(try Data(contentsOf: file) == Data("placeholder".utf8))
            #expect(try Data(contentsOf: URL(fileURLWithPath: recoveryPath)) == Data("staged".utf8))
            #expect(stageNames(in: root).count == 1)
        }
    }

    @Test("trash verification treats only ENOENT as confirmed absence")
    func trashVerificationErrorFailsClosed() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("target")
            #expect(FileManager.default.createFile(
                atPath: file.path,
                contents: Data("keep".utf8)
            ))
            let item = try snapshot(of: file)
            let fileSystem = TrashVerificationFailingFileSystem(code: ENOTDIR)
            let executor = SecureDeletionExecutor(
                fileSystem: fileSystem,
                trashItem: { _ in }
            )

            let result = executor.execute(
                target: item.target,
                expectedSize: 4,
                expectedFingerprint: item.fingerprint,
                mode: .trash
            )

            guard case let .failed(failure) = result else {
                Issue.record("unexpectedly accepted an unverified trash result")
                return
            }
            #expect(failure.reason == .stagingFailed)
            #expect(failure.recoveryPath == nil)
            #expect(try Data(contentsOf: file) == Data("keep".utf8))
            #expect(stageNames(in: root).isEmpty)
            #expect(fileSystem.openedFDs.sorted() == fileSystem.closedFDs.sorted())
        }
    }

    @Test("recovery path is never reported when staged object no longer exists")
    func doesNotReportMissingRecoveryPath() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("target")
            #expect(FileManager.default.createFile(
                atPath: file.path,
                contents: Data("moved".utf8)
            ))
            let item = try snapshot(of: file)
            let fileSystem = TrashVerificationFailingFileSystem(code: EIO)
            let executor = SecureDeletionExecutor(
                fileSystem: fileSystem,
                trashItem: { stagedURL in
                    try FileManager.default.removeItem(at: stagedURL)
                }
            )

            let result = executor.execute(
                target: item.target,
                expectedSize: 5,
                expectedFingerprint: item.fingerprint,
                mode: .trash
            )

            guard case let .failed(failure) = result else {
                Issue.record("expected unverifiable trash failure")
                return
            }
            #expect(failure.reason == .stagingFailed)
            #expect(failure.recoveryPath == nil)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(stageNames(in: root).isEmpty)
            #expect(fileSystem.openedFDs.sorted() == fileSystem.closedFDs.sorted())
        }
    }

    @Test("stage name collisions retry exactly eight unique UUID candidates")
    func stageCollisionRetryLimit() throws {
        try withFixture { root in
            let identity = FileIdentity(device: 7, inode: 9, kind: .regularFile)
            let fileSystem = FailingSecureDeletionFileSystem(
                identity: identity,
                failure: .createDirectory(EEXIST)
            )
            let result = SecureDeletionExecutor(fileSystem: fileSystem).execute(
                target: syntheticTarget(root: root, identity: identity),
                expectedSize: 1,
                expectedFingerprint: nil,
                mode: .permanent
            )

            guard case let .failed(failure) = result else {
                Issue.record("expected stage collision exhaustion")
                return
            }
            #expect(failure.reason == .stagingFailed)
            #expect(fileSystem.createdStageNames.count == 8)
            #expect(Set(fileSystem.createdStageNames).count == 8)
            #expect(fileSystem.createdStageNames.allSatisfy {
                $0.hasPrefix(".mac-cleaner-stage-")
            })
            #expect(fileSystem.openedFDs == [101])
            #expect(fileSystem.closedFDs == [101])
        }
    }

    @Test("POSIX errors map permission missing and disk full precisely")
    func mapsPOSIXErrors() throws {
        try withFixture { root in
            let identity = FileIdentity(device: 7, inode: 9, kind: .regularFile)
            let cases: [(ScriptedFileSystemFailure, FailureReason)] = [
                (.identity(EACCES), .permissionDenied),
                (.identity(ENOENT), .notFound),
                (.createDirectory(ENOSPC), .diskFull),
            ]

            for (script, expectedReason) in cases {
                let fileSystem = FailingSecureDeletionFileSystem(
                    identity: identity,
                    failure: script
                )
                let result = SecureDeletionExecutor(fileSystem: fileSystem).execute(
                    target: syntheticTarget(root: root, identity: identity),
                    expectedSize: 1,
                    expectedFingerprint: nil,
                    mode: .permanent
                )
                guard case let .failed(failure) = result else {
                    Issue.record("expected scripted POSIX failure")
                    continue
                }
                #expect(failure.reason == expectedReason)
                #expect(fileSystem.openedFDs.sorted() == fileSystem.closedFDs.sorted())
            }
        }
    }

    @Test("Cocoa trash out-of-space maps to disk full and rolls back")
    func mapsCocoaTrashDiskFull() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("target")
            #expect(FileManager.default.createFile(atPath: file.path, contents: Data()))
            let item = try snapshot(of: file)
            let executor = SecureDeletionExecutor(trashItem: { _ in
                throw NSError(
                    domain: NSCocoaErrorDomain,
                    code: CocoaError.fileWriteOutOfSpace.rawValue
                )
            })

            let result = executor.execute(
                target: item.target,
                expectedSize: 0,
                expectedFingerprint: item.fingerprint,
                mode: .trash
            )

            guard case let .failed(failure) = result else {
                Issue.record("expected out-of-space trash failure")
                return
            }
            #expect(failure.reason == .diskFull)
            #expect(FileManager.default.fileExists(atPath: file.path))
            #expect(stageNames(in: root).isEmpty)
        }
    }

    @Test("stage open failure closes parent fd preserves target and cleans empty stage")
    func stageOpenFailureCleansUp() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("target")
            #expect(FileManager.default.createFile(atPath: file.path, contents: Data()))
            let item = try snapshot(of: file)
            let fileSystem = StageOpenFailingFileSystem()

            let result = SecureDeletionExecutor(fileSystem: fileSystem).execute(
                target: item.target,
                expectedSize: 0,
                expectedFingerprint: item.fingerprint,
                mode: .permanent
            )

            guard case let .failed(failure) = result else {
                Issue.record("expected stage open failure")
                return
            }
            #expect(failure.reason == .permissionDenied)
            #expect(FileManager.default.fileExists(atPath: file.path))
            #expect(stageNames(in: root).isEmpty)
            #expect(fileSystem.openedFDs.sorted() == fileSystem.closedFDs.sorted())
            #expect(fileSystem.openedFDs.count == fileSystem.closedFDs.count)
        }
    }

    @Test("new failure model descriptions and legacy initializer remain compatible")
    func failureModelCompatibility() {
        #expect(FailureReason.stagingFailed.localizedDescription
            == "无法安全隔离目标，原文件未删除")
        #expect(FailureReason.recoveryRequired.localizedDescription
            == "自动回滚失败，请从隔离路径恢复")
        let legacy = FailedItem(path: "/legacy", error: "unknown")
        #expect(legacy.recoveryPath == nil)
        let recovery = FailedItem(
            path: "/target",
            error: "rollback",
            reason: .recoveryRequired,
            expectedSize: 10,
            recoveryPath: "/stage/target"
        )
        #expect(recovery.recoveryPath == "/stage/target")
    }

    private func withFixture(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("secure-deletion-executor-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }
}

private struct DeletionSnapshot {
    let target: DeletionGuard.ValidatedTarget
    let fingerprint: DeletionContentFingerprint
}

private func snapshot(of url: URL) throws -> DeletionSnapshot {
    let fileSystem = POSIXSecureDeletionFileSystem()
    let parent = url.deletingLastPathComponent()
    let parentFD = try fileSystem.openDirectory(path: parent.path)
    defer { fileSystem.close(parentFD) }
    let identity = try fileSystem.identity(parentFD: parentFD, name: url.lastPathComponent)
    return DeletionSnapshot(
        target: DeletionGuard.ValidatedTarget(
            identity: identity,
            canonicalParentPath: parent.path,
            finalComponent: url.lastPathComponent,
            canonicalPath: url.path
        ),
        fingerprint: try fileSystem.fingerprint(parentFD: parentFD, name: url.lastPathComponent)
    )
}

private func stageNames(in root: URL) -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: root.path))?
        .filter { $0.hasPrefix(".mac-cleaner-stage-") }
        .sorted() ?? []
}

private func overwritePreservingInode(_ url: URL, contents: Data) throws {
    let fd = Darwin.open(url.path, O_WRONLY | O_TRUNC | O_CLOEXEC)
    guard fd >= 0 else {
        throw POSIXTestError(operation: "open", code: errno)
    }
    defer { _ = Darwin.close(fd) }
    try contents.withUnsafeBytes { rawBuffer in
        guard let baseAddress = rawBuffer.baseAddress else { return }
        var written = 0
        while written < rawBuffer.count {
            let count = Darwin.write(
                fd,
                baseAddress.advanced(by: written),
                rawBuffer.count - written
            )
            guard count >= 0 else {
                throw POSIXTestError(operation: "write", code: errno)
            }
            written += count
        }
    }
}

private func syntheticTarget(root: URL, identity: FileIdentity) -> DeletionGuard.ValidatedTarget {
    DeletionGuard.ValidatedTarget(
        identity: identity,
        canonicalParentPath: root.path,
        finalComponent: "target",
        canonicalPath: root.appendingPathComponent("target").path
    )
}

private struct POSIXTestError: Error {
    let operation: String
    let code: Int32
}

private enum TestTrashError: Error {
    case failed
}

private enum ScriptedFileSystemFailure {
    case identity(Int32)
    case createDirectory(Int32)
}

private final class FailingSecureDeletionFileSystem: SecureDeletionFileSystem, @unchecked Sendable {
    private let expectedIdentity: FileIdentity
    private let failure: ScriptedFileSystemFailure
    private let lock = NSLock()
    private var _createdStageNames: [String] = []
    private var _openedFDs: [Int32] = []
    private var _closedFDs: [Int32] = []

    init(identity: FileIdentity, failure: ScriptedFileSystemFailure) {
        self.expectedIdentity = identity
        self.failure = failure
    }

    var createdStageNames: [String] { locked { _createdStageNames } }
    var openedFDs: [Int32] { locked { _openedFDs } }
    var closedFDs: [Int32] { locked { _closedFDs } }

    func openDirectory(path: String) throws -> Int32 {
        locked { _openedFDs.append(101) }
        return 101
    }

    func close(_ fd: Int32) {
        locked { _closedFDs.append(fd) }
    }

    func identity(parentFD: Int32, name: String) throws -> FileIdentity {
        if case let .identity(code) = failure {
            throw SecureDeletionFileSystemError(operation: "fstatat", path: name, code: code)
        }
        return expectedIdentity
    }

    func identity(directoryFD: Int32) throws -> FileIdentity { expectedIdentity }

    func fingerprint(parentFD: Int32, name: String) throws -> DeletionContentFingerprint {
        DeletionContentFingerprint(modificationNanoseconds: 0, logicalSize: 0)
    }

    func createDirectory(parentFD: Int32, name: String, mode: mode_t) throws {
        locked { _createdStageNames.append(name) }
        if case let .createDirectory(code) = failure {
            throw SecureDeletionFileSystemError(operation: "mkdirat", path: name, code: code)
        }
    }

    func openDirectory(parentFD: Int32, name: String) throws -> Int32 {
        Issue.record("unexpected relative directory open")
        return -1
    }

    func rename(
        fromParentFD: Int32,
        fromName: String,
        toParentFD: Int32,
        toName: String
    ) throws {
        Issue.record("unexpected rename")
    }

    func unlink(parentFD: Int32, name: String, removeDirectory: Bool) throws {
        Issue.record("unexpected unlink")
    }

    func childNames(directoryFD: Int32) throws -> [String] {
        Issue.record("unexpected child enumeration")
        return []
    }

    @discardableResult
    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

private final class StageOpenFailingFileSystem: SecureDeletionFileSystem, @unchecked Sendable {
    private let base = POSIXSecureDeletionFileSystem()
    private let lock = NSLock()
    private var _openedFDs: [Int32] = []
    private var _closedFDs: [Int32] = []

    var openedFDs: [Int32] { locked { _openedFDs } }
    var closedFDs: [Int32] { locked { _closedFDs } }

    func openDirectory(path: String) throws -> Int32 {
        let fd = try base.openDirectory(path: path)
        locked { _openedFDs.append(fd) }
        return fd
    }

    func close(_ fd: Int32) {
        locked { _closedFDs.append(fd) }
        base.close(fd)
    }

    func identity(parentFD: Int32, name: String) throws -> FileIdentity {
        try base.identity(parentFD: parentFD, name: name)
    }

    func identity(directoryFD: Int32) throws -> FileIdentity {
        try base.identity(directoryFD: directoryFD)
    }

    func fingerprint(parentFD: Int32, name: String) throws -> DeletionContentFingerprint {
        try base.fingerprint(parentFD: parentFD, name: name)
    }

    func createDirectory(parentFD: Int32, name: String, mode: mode_t) throws {
        try base.createDirectory(parentFD: parentFD, name: name, mode: mode)
    }

    func openDirectory(parentFD: Int32, name: String) throws -> Int32 {
        throw SecureDeletionFileSystemError(operation: "openat", path: name, code: EACCES)
    }

    func rename(
        fromParentFD: Int32,
        fromName: String,
        toParentFD: Int32,
        toName: String
    ) throws {
        try base.rename(
            fromParentFD: fromParentFD,
            fromName: fromName,
            toParentFD: toParentFD,
            toName: toName
        )
    }

    func unlink(parentFD: Int32, name: String, removeDirectory: Bool) throws {
        try base.unlink(parentFD: parentFD, name: name, removeDirectory: removeDirectory)
    }

    func childNames(directoryFD: Int32) throws -> [String] {
        try base.childNames(directoryFD: directoryFD)
    }

    @discardableResult
    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

private final class TrashVerificationFailingFileSystem: SecureDeletionFileSystem, @unchecked Sendable {
    private let base = POSIXSecureDeletionFileSystem()
    private let injectedCode: Int32
    private let lock = NSLock()
    private var identityCallCount = 0
    private var _openedFDs: [Int32] = []
    private var _closedFDs: [Int32] = []

    init(code: Int32) {
        injectedCode = code
    }

    var openedFDs: [Int32] { locked { _openedFDs } }
    var closedFDs: [Int32] { locked { _closedFDs } }

    func openDirectory(path: String) throws -> Int32 {
        let fd = try base.openDirectory(path: path)
        locked { _openedFDs.append(fd) }
        return fd
    }

    func close(_ fd: Int32) {
        locked { _closedFDs.append(fd) }
        base.close(fd)
    }

    func identity(parentFD: Int32, name: String) throws -> FileIdentity {
        let call = locked {
            identityCallCount += 1
            return identityCallCount
        }
        if call == 3 {
            throw SecureDeletionFileSystemError(
                operation: "fstatat",
                path: name,
                code: injectedCode
            )
        }
        return try base.identity(parentFD: parentFD, name: name)
    }

    func identity(directoryFD: Int32) throws -> FileIdentity {
        try base.identity(directoryFD: directoryFD)
    }

    func fingerprint(parentFD: Int32, name: String) throws -> DeletionContentFingerprint {
        try base.fingerprint(parentFD: parentFD, name: name)
    }

    func createDirectory(parentFD: Int32, name: String, mode: mode_t) throws {
        try base.createDirectory(parentFD: parentFD, name: name, mode: mode)
    }

    func openDirectory(parentFD: Int32, name: String) throws -> Int32 {
        let fd = try base.openDirectory(parentFD: parentFD, name: name)
        locked { _openedFDs.append(fd) }
        return fd
    }

    func rename(
        fromParentFD: Int32,
        fromName: String,
        toParentFD: Int32,
        toName: String
    ) throws {
        try base.rename(
            fromParentFD: fromParentFD,
            fromName: fromName,
            toParentFD: toParentFD,
            toName: toName
        )
    }

    func unlink(parentFD: Int32, name: String, removeDirectory: Bool) throws {
        try base.unlink(parentFD: parentFD, name: name, removeDirectory: removeDirectory)
    }

    func childNames(directoryFD: Int32) throws -> [String] {
        try base.childNames(directoryFD: directoryFD)
    }

    @discardableResult
    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue: Value

    init(_ value: Value) {
        storedValue = value
    }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return storedValue
    }

    func withLock(_ body: (inout Value) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&storedValue)
    }
}

private extension Array {
    var only: Element? { count == 1 ? self[0] : nil }
}

private final class TrackingSecureDeletionFileSystem: SecureDeletionFileSystem, @unchecked Sendable {
    private let base = POSIXSecureDeletionFileSystem()
    private let lock = NSLock()
    private var _absoluteOpenPaths: [String] = []
    private var _openedFDs: [Int32] = []
    private var _closedFDs: [Int32] = []

    var absoluteOpenPaths: [String] { locked { _absoluteOpenPaths } }
    var openedFDs: [Int32] { locked { _openedFDs } }
    var closedFDs: [Int32] { locked { _closedFDs } }

    func openDirectory(path: String) throws -> Int32 {
        let fd = try base.openDirectory(path: path)
        locked {
            _absoluteOpenPaths.append(path)
            _openedFDs.append(fd)
        }
        return fd
    }

    func close(_ fd: Int32) {
        locked { _closedFDs.append(fd) }
        base.close(fd)
    }

    func identity(parentFD: Int32, name: String) throws -> FileIdentity {
        try base.identity(parentFD: parentFD, name: name)
    }

    func identity(directoryFD: Int32) throws -> FileIdentity {
        try base.identity(directoryFD: directoryFD)
    }

    func fingerprint(parentFD: Int32, name: String) throws -> DeletionContentFingerprint {
        try base.fingerprint(parentFD: parentFD, name: name)
    }

    func createDirectory(parentFD: Int32, name: String, mode: mode_t) throws {
        try base.createDirectory(parentFD: parentFD, name: name, mode: mode)
    }

    func openDirectory(parentFD: Int32, name: String) throws -> Int32 {
        let fd = try base.openDirectory(parentFD: parentFD, name: name)
        locked { _openedFDs.append(fd) }
        return fd
    }

    func rename(
        fromParentFD: Int32,
        fromName: String,
        toParentFD: Int32,
        toName: String
    ) throws {
        try base.rename(
            fromParentFD: fromParentFD,
            fromName: fromName,
            toParentFD: toParentFD,
            toName: toName
        )
    }

    func unlink(parentFD: Int32, name: String, removeDirectory: Bool) throws {
        try base.unlink(parentFD: parentFD, name: name, removeDirectory: removeDirectory)
    }

    func childNames(directoryFD: Int32) throws -> [String] {
        try base.childNames(directoryFD: directoryFD)
    }

    @discardableResult
    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
