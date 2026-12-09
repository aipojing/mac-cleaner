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
            var status = stat()
            #expect(lstat(file.path, &status) == 0)
            let allocated = max(0, Int64(status.st_blocks)) * 512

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
            // 实际释放是删除时的已分配块，不再等于 5 字节逻辑大小。
            #expect(item.actualFreed == allocated)
            #expect(!item.freedIsEstimated)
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

    @Test("child swap after identity never deletes the replacement or reports cleaned")
    func rejectsRegularChildSwapBeforeIsolation() throws {
        try withFixture { root in
            let tree = root.appendingPathComponent("tree")
            try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: false)
            let child = tree.appendingPathComponent("victim")
            let escaped = root.appendingPathComponent("escaped-original")
            #expect(FileManager.default.createFile(
                atPath: child.path,
                contents: Data("original".utf8)
            ))
            let targetSnapshot = try snapshot(of: tree)
            let posix = POSIXSecureDeletionFileSystem()
            let rootFD = try posix.openDirectory(path: root.path)
            defer { posix.close(rootFD) }
            let heldTreeFD = try posix.openDirectory(path: tree.path)
            defer { posix.close(heldTreeFD) }
            let replacementIdentity = LockedBox<FileIdentity?>(nil)
            let tracking = TrackingSecureDeletionFileSystem()
            let hooks = SecureDeletionHooks(afterChildIdentityBeforeIsolation: { name in
                guard name == "victim" else { return }
                do {
                    try posix.rename(
                        fromParentFD: heldTreeFD,
                        fromName: "victim",
                        toParentFD: rootFD,
                        toName: "escaped-original"
                    )
                    try createRelativeFile(
                        parentFD: heldTreeFD,
                        name: "victim",
                        contents: Data("replacement".utf8)
                    )
                    let identity = try posix.identity(
                        parentFD: heldTreeFD,
                        name: "victim"
                    )
                    replacementIdentity.withLock { $0 = identity }
                } catch {
                    Issue.record("could not arrange child swap: \(error)")
                }
            })

            let result = SecureDeletionExecutor(fileSystem: tracking, hooks: hooks).execute(
                target: targetSnapshot.target,
                expectedSize: 8,
                expectedFingerprint: targetSnapshot.fingerprint,
                mode: .permanent
            )

            guard case let .failed(failure) = result else {
                Issue.record("child swap must fail closed")
                return
            }
            #expect(failure.reason == .recoveryRequired)
            #expect(failure.recoveryPath == nil)
            #expect(try Data(contentsOf: escaped) == Data("original".utf8))
            #expect(!FileManager.default.fileExists(atPath: tree.path))
            let bundle = try #require(quarantineBundle(in: root))
            let bundleEntries = try FileManager.default.contentsOfDirectory(
                at: bundle,
                includingPropertiesForKeys: nil
            )
            let expectedReplacementIdentity = try #require(replacementIdentity.value)
            let replacement = try #require(bundleEntries.first {
                try snapshot(of: $0).target.identity == expectedReplacementIdentity
            })
            #expect(try Data(contentsOf: replacement) == Data("replacement".utf8))
            #expect(stageNames(in: root).count == 1)
            #expect(tracking.openedFDs.sorted() == tracking.closedFDs.sorted())
            #expect(tracking.openedFDs.count == tracking.closedFDs.count)
        }
    }

    @Test("directory swap after final identity never deletes the replacement or reports cleaned")
    func rejectsChildDirectorySwapBeforeRemoval() throws {
        try withFixture { root in
            let tree = root.appendingPathComponent("tree")
            let child = tree.appendingPathComponent("victim-directory")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
            let snapshot = try snapshot(of: tree)
            let posix = POSIXSecureDeletionFileSystem()
            let rootFD = try posix.openDirectory(path: root.path)
            defer { posix.close(rootFD) }
            let heldTreeFD = try posix.openDirectory(path: tree.path)
            defer { posix.close(heldTreeFD) }
            let tracking = TrackingSecureDeletionFileSystem()
            let hooks = SecureDeletionHooks(
                afterChildDirectoryIdentityBeforeRemoval: { name in
                    guard name == "victim-directory" else { return }
                    do {
                        do {
                            try posix.rename(
                                fromParentFD: heldTreeFD,
                                fromName: "victim-directory",
                                toParentFD: rootFD,
                                toName: "escaped-directory"
                            )
                        } catch let error as SecureDeletionFileSystemError where error.code == ENOENT {
                            // The quarantine implementation has already moved A away.
                        }
                        try posix.createDirectory(
                            parentFD: heldTreeFD,
                            name: "victim-directory",
                            mode: 0o700
                        )
                    } catch {
                        Issue.record("could not arrange child-directory swap: \(error)")
                    }
                }
            )

            let result = SecureDeletionExecutor(fileSystem: tracking, hooks: hooks).execute(
                target: snapshot.target,
                expectedSize: 0,
                expectedFingerprint: snapshot.fingerprint,
                mode: .permanent
            )

            guard case .failed = result else {
                Issue.record("child-directory swap must fail closed")
                return
            }
            var isDirectory: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: child.path, isDirectory: &isDirectory))
            #expect(isDirectory.boolValue)
            #expect(stageNames(in: root).isEmpty)
            #expect(tracking.openedFDs.sorted() == tracking.closedFDs.sorted())
            #expect(tracking.openedFDs.count == tracking.closedFDs.count)
        }
    }

    @Test("child restore conflict returns a live quarantine recovery bundle")
    func childRestoreConflictPublishesQuarantineBundle() throws {
        try withFixture { root in
            let tree = root.appendingPathComponent("tree")
            let child = tree.appendingPathComponent("victim-directory")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
            let targetSnapshot = try snapshot(of: tree)
            let childIdentity = try snapshot(of: child).target.identity
            let posix = POSIXSecureDeletionFileSystem()
            let heldRootFD = try posix.openDirectory(path: tree.path)
            defer { posix.close(heldRootFD) }
            let heldChildFD = try posix.openDirectory(path: child.path)
            defer { posix.close(heldChildFD) }
            let replacementIdentity = LockedBox<FileIdentity?>(nil)
            let didArrangeRace = LockedBox(false)
            let tracking = TrackingSecureDeletionFileSystem()
            let hooks = SecureDeletionHooks(
                afterChildDirectoryIdentityBeforeRemoval: { name in
                    guard name == "victim-directory", !didArrangeRace.value else { return }
                    didArrangeRace.withLock { $0 = true }
                    do {
                        try posix.createDirectory(
                            parentFD: heldRootFD,
                            name: "victim-directory",
                            mode: 0o700
                        )
                        try createRelativeFile(
                            parentFD: heldRootFD,
                            name: "victim-directory/replacement-marker",
                            contents: Data("replacement".utf8)
                        )
                        let identity = try posix.identity(
                            parentFD: heldRootFD,
                            name: "victim-directory"
                        )
                        replacementIdentity.withLock { $0 = identity }
                        try createRelativeFile(
                            parentFD: heldChildFD,
                            name: "late-entry",
                            contents: Data("original-late".utf8)
                        )
                    } catch {
                        Issue.record("could not arrange child restore conflict: \(error)")
                    }
                }
            )

            let result = SecureDeletionExecutor(
                fileSystem: tracking,
                hooks: hooks
            ).execute(
                target: targetSnapshot.target,
                expectedSize: 0,
                expectedFingerprint: targetSnapshot.fingerprint,
                mode: .permanent
            )

            guard case let .failed(failure) = result else {
                Issue.record("child restore conflict must require recovery")
                return
            }
            #expect(failure.reason == .recoveryRequired)
            let recoveryPath = try #require(failure.recoveryPath)
            let recoveryBundle = URL(fileURLWithPath: recoveryPath)
            let bundleEntries = try FileManager.default.contentsOfDirectory(
                at: recoveryBundle,
                includingPropertiesForKeys: nil
            )
            let recoveredRoot = try #require(bundleEntries.first {
                try snapshot(of: $0).target.identity == targetSnapshot.target.identity
            })
            let recoveredChild = try #require(bundleEntries.first {
                try snapshot(of: $0).target.identity == childIdentity
            })

            let replacement = recoveredRoot.appendingPathComponent("victim-directory")
            let expectedReplacementIdentity = try #require(replacementIdentity.value)
            #expect(try snapshot(of: replacement).target.identity == expectedReplacementIdentity)
            #expect(try Data(contentsOf: replacement.appendingPathComponent("replacement-marker"))
                == Data("replacement".utf8))
            #expect(try snapshot(of: recoveredChild).target.identity == childIdentity)
            #expect(try Data(contentsOf: recoveredChild.appendingPathComponent("late-entry"))
                == Data("original-late".utf8))
            #expect(!FileManager.default.fileExists(atPath: tree.path))
            #expect(stageNames(in: root).count == 1)
            #expect(tracking.openedFDs.sorted() == tracking.closedFDs.sorted())
            #expect(tracking.openedFDs.count == tracking.closedFDs.count)
            #expect(tracking.openedFDs.count == 6)
        }
    }

    @Test("post-isolation identity error and restore conflict preserve nested recovery bundle")
    func postIsolationVerificationFailurePublishesNestedBundle() throws {
        try withFixture { root in
            let tree = root.appendingPathComponent("tree")
            let ancestor = tree.appendingPathComponent("ancestor")
            let victim = ancestor.appendingPathComponent("victim")
            try FileManager.default.createDirectory(at: ancestor, withIntermediateDirectories: true)
            #expect(FileManager.default.createFile(
                atPath: victim.path,
                contents: Data("original".utf8)
            ))
            let rootSnapshot = try snapshot(of: tree)
            let ancestorIdentity = try snapshot(of: ancestor).target.identity
            let victimIdentity = try snapshot(of: victim).target.identity
            let posix = POSIXSecureDeletionFileSystem()
            let heldAncestorFD = try posix.openDirectory(path: ancestor.path)
            defer { posix.close(heldAncestorFD) }
            let replacementIdentity = LockedBox<FileIdentity?>(nil)
            let tracking = TrackingSecureDeletionFileSystem(
                failingPostIsolationIdentityFor: "victim",
                afterFailingIsolationRename: {
                    do {
                        try createRelativeFile(
                            parentFD: heldAncestorFD,
                            name: "victim",
                            contents: Data("replacement".utf8)
                        )
                        let identity = try posix.identity(
                            parentFD: heldAncestorFD,
                            name: "victim"
                        )
                        replacementIdentity.withLock { $0 = identity }
                    } catch {
                        Issue.record("could not arrange post-isolation restore conflict: \(error)")
                    }
                }
            )

            let result = SecureDeletionExecutor(fileSystem: tracking).execute(
                target: rootSnapshot.target,
                expectedSize: 8,
                expectedFingerprint: rootSnapshot.fingerprint,
                mode: .permanent
            )

            guard case let .failed(failure) = result else {
                Issue.record("post-isolation verification failure must require recovery")
                return
            }
            #expect(tracking.didInjectPostIsolationIdentityFailure)
            #expect(failure.reason == .recoveryRequired)
            guard let recoveryPath = failure.recoveryPath else {
                Issue.record("exact stranded entries must publish a live recovery bundle")
                return
            }
            let recoveryBundle = URL(fileURLWithPath: recoveryPath)
            #expect(recoveryBundle.lastPathComponent.hasPrefix(".mac-cleaner-delete-"))
            #expect(recoveryBundle.deletingLastPathComponent().lastPathComponent
                .hasPrefix(".mac-cleaner-stage-"))
            let bundleEntries = try FileManager.default.contentsOfDirectory(
                at: recoveryBundle,
                includingPropertiesForKeys: nil
            )
            #expect(bundleEntries.count == 3)
            _ = try #require(bundleEntries.first {
                try snapshot(of: $0).target.identity == rootSnapshot.target.identity
            })
            let recoveredAncestor = try #require(bundleEntries.first {
                try snapshot(of: $0).target.identity == ancestorIdentity
            })
            let recoveredVictim = try #require(bundleEntries.first {
                try snapshot(of: $0).target.identity == victimIdentity
            })
            #expect(try Data(contentsOf: recoveredVictim) == Data("original".utf8))

            let replacement = recoveredAncestor.appendingPathComponent("victim")
            let expectedReplacementIdentity = try #require(replacementIdentity.value)
            #expect(try snapshot(of: replacement).target.identity == expectedReplacementIdentity)
            #expect(try Data(contentsOf: replacement) == Data("replacement".utf8))
            #expect(!FileManager.default.fileExists(atPath: tree.path))
            #expect(stageNames(in: root).count == 1)
            #expect(tracking.openedFDs.sorted() == tracking.closedFDs.sorted())
            #expect(tracking.openedFDs.count == tracking.closedFDs.count)
            #expect(tracking.openedFDs.count == 6)
        }
    }

    @Test("post-isolation identity error rethrows only after exact restore")
    func postIsolationVerificationFailureRestoresExactEntry() throws {
        try withFixture { root in
            let tree = root.appendingPathComponent("tree")
            try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: false)
            let victim = tree.appendingPathComponent("victim")
            #expect(FileManager.default.createFile(
                atPath: victim.path,
                contents: Data("original".utf8)
            ))
            let targetSnapshot = try snapshot(of: tree)
            let victimIdentity = try snapshot(of: victim).target.identity
            let tracking = TrackingSecureDeletionFileSystem(
                failingPostIsolationIdentityFor: "victim"
            )

            let result = SecureDeletionExecutor(fileSystem: tracking).execute(
                target: targetSnapshot.target,
                expectedSize: 8,
                expectedFingerprint: targetSnapshot.fingerprint,
                mode: .permanent
            )

            guard case let .failed(failure) = result else {
                Issue.record("post-isolation metadata error must fail")
                return
            }
            #expect(tracking.didInjectPostIsolationIdentityFailure)
            #expect(failure.reason == .unknown)
            #expect(failure.recoveryPath == nil)
            #expect(try snapshot(of: victim).target.identity == victimIdentity)
            #expect(try Data(contentsOf: victim) == Data("original".utf8))
            #expect(stageNames(in: root).isEmpty)
            #expect(tracking.openedFDs.sorted() == tracking.closedFDs.sorted())
            #expect(tracking.openedFDs.count == 4)
        }
    }

    @Test("enumerated quarantine file swap fails closed without deleting replacement")
    func rejectsQuarantinedRootFileSwapBeforeRemoval() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("target")
            let escaped = root.appendingPathComponent("escaped-original")
            #expect(FileManager.default.createFile(
                atPath: file.path,
                contents: Data("original".utf8)
            ))
            let item = try snapshot(of: file)
            let posix = POSIXSecureDeletionFileSystem()
            let rootFD = try posix.openDirectory(path: root.path)
            defer { posix.close(rootFD) }
            let tracking = TrackingSecureDeletionFileSystem()
            let replacementName = LockedBox<String?>(nil)
            let replacementIdentity = LockedBox<FileIdentity?>(nil)
            let hooks = SecureDeletionHooks(
                afterIsolatedEntryBoundBeforeRemoval: { quarantineFD, name, identity in
                    guard identity.kind == .regularFile, replacementName.value == nil else { return }
                    do {
                        try posix.rename(
                            fromParentFD: quarantineFD,
                            fromName: name,
                            toParentFD: rootFD,
                            toName: "escaped-original"
                        )
                        try createRelativeFile(
                            parentFD: quarantineFD,
                            name: name,
                            contents: Data("replacement".utf8)
                        )
                        let identity = try posix.identity(parentFD: quarantineFD, name: name)
                        replacementName.withLock { $0 = name }
                        replacementIdentity.withLock { $0 = identity }
                    } catch {
                        Issue.record("could not arrange quarantine file swap: \(error)")
                    }
                }
            )

            let result = SecureDeletionExecutor(fileSystem: tracking, hooks: hooks).execute(
                target: item.target,
                expectedSize: 8,
                expectedFingerprint: item.fingerprint,
                mode: .permanent
            )

            guard case .failed = result else {
                Issue.record("quarantine file swap must fail closed")
                return
            }
            #expect(try Data(contentsOf: escaped) == Data("original".utf8))
            let name = try #require(replacementName.value)
            let replacement = try #require(quarantineEntry(in: root, name: name))
            let expectedReplacementIdentity = try #require(replacementIdentity.value)
            #expect(try Data(contentsOf: replacement) == Data("replacement".utf8))
            #expect(try snapshot(of: replacement).target.identity
                == expectedReplacementIdentity)
            #expect(tracking.openedFDs.sorted() == tracking.closedFDs.sorted())
            #expect(tracking.openedFDs.count == tracking.closedFDs.count)
        }
    }

    @Test("enumerated quarantine directory swap fails closed without deleting replacement")
    func rejectsQuarantinedRootDirectorySwapBeforeRemoval() throws {
        try withFixture { root in
            let tree = root.appendingPathComponent("tree")
            let escaped = root.appendingPathComponent("escaped-original-directory")
            try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: false)
            let item = try snapshot(of: tree)
            let posix = POSIXSecureDeletionFileSystem()
            let rootFD = try posix.openDirectory(path: root.path)
            defer { posix.close(rootFD) }
            let tracking = TrackingSecureDeletionFileSystem()
            let replacementName = LockedBox<String?>(nil)
            let replacementIdentity = LockedBox<FileIdentity?>(nil)
            let hooks = SecureDeletionHooks(
                afterIsolatedEntryBoundBeforeRemoval: { quarantineFD, name, identity in
                    guard identity.kind == .directory, replacementName.value == nil else { return }
                    do {
                        try posix.rename(
                            fromParentFD: quarantineFD,
                            fromName: name,
                            toParentFD: rootFD,
                            toName: "escaped-original-directory"
                        )
                        try posix.createDirectory(
                            parentFD: quarantineFD,
                            name: name,
                            mode: 0o700
                        )
                        let identity = try posix.identity(parentFD: quarantineFD, name: name)
                        replacementName.withLock { $0 = name }
                        replacementIdentity.withLock { $0 = identity }
                    } catch {
                        Issue.record("could not arrange quarantine directory swap: \(error)")
                    }
                }
            )

            let result = SecureDeletionExecutor(fileSystem: tracking, hooks: hooks).execute(
                target: item.target,
                expectedSize: 0,
                expectedFingerprint: item.fingerprint,
                mode: .permanent
            )

            guard case .failed = result else {
                Issue.record("quarantine directory swap must fail closed")
                return
            }
            #expect(FileManager.default.fileExists(atPath: escaped.path))
            let name = try #require(replacementName.value)
            let replacement = try #require(quarantineEntry(in: root, name: name))
            let expectedReplacementIdentity = try #require(replacementIdentity.value)
            var isDirectory: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: replacement.path, isDirectory: &isDirectory))
            #expect(isDirectory.boolValue)
            #expect(try snapshot(of: replacement).target.identity
                == expectedReplacementIdentity)
            #expect(tracking.openedFDs.sorted() == tracking.closedFDs.sorted())
            #expect(tracking.openedFDs.count == tracking.closedFDs.count)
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

    @Test("stage replacement between create and open is rejected and preserved")
    func bindsCreatedStageToOpenedDescriptor() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("target")
            #expect(FileManager.default.createFile(
                atPath: file.path,
                contents: Data("keep".utf8)
            ))
            let item = try snapshot(of: file)
            let escapedStage = root.appendingPathComponent("escaped-created-stage")
            let replacementStage = LockedBox<URL?>(nil)
            let tracking = TrackingSecureDeletionFileSystem()
            let hooks = SecureDeletionHooks(afterStageCreatedBeforeOpen: { stageName in
                let stage = root.appendingPathComponent(stageName)
                do {
                    try FileManager.default.moveItem(at: stage, to: escapedStage)
                    try FileManager.default.createDirectory(
                        at: stage,
                        withIntermediateDirectories: false,
                        attributes: [.posixPermissions: NSNumber(value: 0o700)]
                    )
                    replacementStage.withLock { $0 = stage }
                } catch {
                    Issue.record("could not arrange create-open stage replacement: \(error)")
                }
            })

            let result = SecureDeletionExecutor(
                fileSystem: tracking,
                hooks: hooks
            ).execute(
                target: item.target,
                expectedSize: 4,
                expectedFingerprint: item.fingerprint,
                mode: .permanent
            )

            guard case let .failed(failure) = result else {
                Issue.record("stage create-open replacement must fail closed")
                return
            }
            #expect(failure.recoveryPath == nil)
            #expect(try Data(contentsOf: file) == Data("keep".utf8))
            #expect(FileManager.default.fileExists(atPath: escapedStage.path))
            let replacement = try #require(replacementStage.value)
            #expect(FileManager.default.fileExists(atPath: replacement.path))
            #expect(tracking.openedFDs.sorted() == tracking.closedFDs.sorted())
            #expect(tracking.openedFDs.count == tracking.closedFDs.count)
        }
    }

    @Test("quarantine open failure removes the bound intermediate directory")
    func quarantineOpenFailureCleansUp() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("target")
            #expect(FileManager.default.createFile(
                atPath: file.path,
                contents: Data("keep".utf8)
            ))
            let item = try snapshot(of: file)
            let tracking = TrackingSecureDeletionFileSystem(
                relativeOpenFailurePrefix: ".mac-cleaner-delete-"
            )

            let result = SecureDeletionExecutor(fileSystem: tracking).execute(
                target: item.target,
                expectedSize: 4,
                expectedFingerprint: item.fingerprint,
                mode: .permanent
            )

            guard case let .failed(failure) = result else {
                Issue.record("expected quarantine open failure")
                return
            }
            #expect(failure.reason == .permissionDenied)
            #expect(try Data(contentsOf: file) == Data("keep".utf8))
            #expect(stageNames(in: root).isEmpty)
            #expect(tracking.openedFDs.sorted() == tracking.closedFDs.sorted())
            #expect(tracking.openedFDs.count == tracking.closedFDs.count)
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

    @Test("recovery path is withheld when staged target was replaced")
    func rollbackNeverPublishesReplacementRecoveryPath() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("target")
            let escaped = root.appendingPathComponent("escaped-original")
            #expect(FileManager.default.createFile(
                atPath: file.path,
                contents: Data("original".utf8)
            ))
            let item = try snapshot(of: file)
            let tracking = TrackingSecureDeletionFileSystem()
            let stagedReplacement = LockedBox<URL?>(nil)
            let hooks = SecureDeletionHooks(afterStagingBeforeIdentityCheck: {
                guard let stageName = stageNames(in: root).only else {
                    Issue.record("missing active stage")
                    return
                }
                let stagedFile = root.appendingPathComponent(stageName)
                    .appendingPathComponent("target")
                do {
                    try FileManager.default.moveItem(at: stagedFile, to: escaped)
                    #expect(FileManager.default.createFile(
                        atPath: stagedFile.path,
                        contents: Data("replacement".utf8)
                    ))
                    #expect(FileManager.default.createFile(
                        atPath: file.path,
                        contents: Data("placeholder".utf8)
                    ))
                    stagedReplacement.withLock { $0 = stagedFile }
                } catch {
                    Issue.record("could not arrange staged replacement: \(error)")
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
                Issue.record("expected conservative recovery failure")
                return
            }
            #expect(failure.reason == .recoveryRequired)
            #expect(failure.recoveryPath == nil)
            #expect(try Data(contentsOf: file) == Data("placeholder".utf8))
            #expect(try Data(contentsOf: escaped) == Data("original".utf8))
            let replacement = try #require(stagedReplacement.value)
            #expect(try Data(contentsOf: replacement) == Data("replacement".utf8))
            #expect(tracking.openedFDs.sorted() == tracking.closedFDs.sorted())
            #expect(tracking.openedFDs.count == tracking.closedFDs.count)
        }
    }

    @Test("recovery path is withheld when the stage directory binding changed")
    func rollbackNeverPublishesPathThroughReplacementStage() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("target")
            #expect(FileManager.default.createFile(
                atPath: file.path,
                contents: Data("original".utf8)
            ))
            let item = try snapshot(of: file)
            let escapedStage = root.appendingPathComponent("escaped-stage")
            let replacementStage = LockedBox<URL?>(nil)
            let tracking = TrackingSecureDeletionFileSystem()
            let hooks = SecureDeletionHooks(afterStagingBeforeIdentityCheck: {
                guard let stageName = stageNames(in: root).only else {
                    Issue.record("missing active stage")
                    return
                }
                let stage = root.appendingPathComponent(stageName)
                do {
                    try FileManager.default.moveItem(at: stage, to: escapedStage)
                    try overwritePreservingInode(
                        escapedStage.appendingPathComponent("target"),
                        contents: Data("changed".utf8)
                    )
                    #expect(FileManager.default.createFile(
                        atPath: file.path,
                        contents: Data("placeholder".utf8)
                    ))
                    try FileManager.default.createDirectory(
                        at: stage,
                        withIntermediateDirectories: false,
                        attributes: [.posixPermissions: NSNumber(value: 0o700)]
                    )
                    #expect(FileManager.default.createFile(
                        atPath: stage.appendingPathComponent("target").path,
                        contents: Data("replacement".utf8)
                    ))
                    replacementStage.withLock { $0 = stage }
                } catch {
                    Issue.record("could not arrange replacement stage recovery: \(error)")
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
            #expect(failure.recoveryPath == nil)
            #expect(try Data(contentsOf: file) == Data("placeholder".utf8))
            #expect(try Data(contentsOf: escapedStage.appendingPathComponent("target"))
                == Data("changed".utf8))
            let replacement = try #require(replacementStage.value)
            #expect(try Data(contentsOf: replacement.appendingPathComponent("target"))
                == Data("replacement".utf8))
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

    @Test("stage replacement before trash is rejected without invoking handler on replacement")
    func trashRejectsReplacedStageBeforeHandler() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("target")
            #expect(FileManager.default.createFile(
                atPath: file.path,
                contents: Data("original".utf8)
            ))
            let item = try snapshot(of: file)
            let escapedStage = root.appendingPathComponent("escaped-trash-stage")
            let replacementStage = LockedBox<URL?>(nil)
            let handlerCalled = LockedBox(false)
            let tracking = TrackingSecureDeletionFileSystem()
            let hooks = SecureDeletionHooks(beforeTrashStageBindingCheck: { stageName in
                let stage = root.appendingPathComponent(stageName)
                do {
                    try FileManager.default.moveItem(at: stage, to: escapedStage)
                    try FileManager.default.createDirectory(
                        at: stage,
                        withIntermediateDirectories: false,
                        attributes: [.posixPermissions: NSNumber(value: 0o700)]
                    )
                    #expect(FileManager.default.createFile(
                        atPath: stage.appendingPathComponent("target").path,
                        contents: Data("replacement".utf8)
                    ))
                    replacementStage.withLock { $0 = stage }
                } catch {
                    Issue.record("could not arrange pre-trash stage replacement: \(error)")
                }
            })
            let executor = SecureDeletionExecutor(
                fileSystem: tracking,
                hooks: hooks,
                trashItem: { replacementURL in
                    handlerCalled.withLock { $0 = true }
                    try FileManager.default.removeItem(at: replacementURL)
                }
            )

            let result = executor.execute(
                target: item.target,
                expectedSize: 8,
                expectedFingerprint: item.fingerprint,
                mode: .trash
            )

            guard case .failed = result else {
                Issue.record("replaced trash stage must fail closed")
                return
            }
            #expect(!handlerCalled.value)
            #expect(try Data(contentsOf: file) == Data("original".utf8))
            let replacement = try #require(replacementStage.value)
            #expect(try Data(contentsOf: replacement.appendingPathComponent("target"))
                == Data("replacement".utf8))
            #expect(FileManager.default.fileExists(atPath: escapedStage.path))
            #expect(tracking.openedFDs.sorted() == tracking.closedFDs.sorted())
            #expect(tracking.openedFDs.count == tracking.closedFDs.count)
        }
    }

    @Test("stage replacement after trash is detected and replacement remains untouched")
    func trashVerifiesStageBindingAfterHandler() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("target")
            #expect(FileManager.default.createFile(
                atPath: file.path,
                contents: Data("original".utf8)
            ))
            let item = try snapshot(of: file)
            let escapedStage = root.appendingPathComponent("escaped-post-trash-stage")
            let replacementStage = LockedBox<URL?>(nil)
            let tracking = TrackingSecureDeletionFileSystem()
            let executor = SecureDeletionExecutor(
                fileSystem: tracking,
                trashItem: { stagedURL in
                    try FileManager.default.removeItem(at: stagedURL)
                    let stage = stagedURL.deletingLastPathComponent()
                    try FileManager.default.moveItem(at: stage, to: escapedStage)
                    try FileManager.default.createDirectory(
                        at: stage,
                        withIntermediateDirectories: false,
                        attributes: [.posixPermissions: NSNumber(value: 0o700)]
                    )
                    #expect(FileManager.default.createFile(
                        atPath: stage.appendingPathComponent("target").path,
                        contents: Data("replacement".utf8)
                    ))
                    replacementStage.withLock { $0 = stage }
                }
            )

            let result = executor.execute(
                target: item.target,
                expectedSize: 8,
                expectedFingerprint: item.fingerprint,
                mode: .trash
            )

            guard case let .failed(failure) = result else {
                Issue.record("post-trash stage replacement must fail closed")
                return
            }
            #expect(failure.recoveryPath == nil)
            let replacement = try #require(replacementStage.value)
            #expect(try Data(contentsOf: replacement.appendingPathComponent("target"))
                == Data("replacement".utf8))
            #expect(FileManager.default.fileExists(atPath: escapedStage.path))
            #expect(tracking.openedFDs.sorted() == tracking.closedFDs.sorted())
            #expect(tracking.openedFDs.count == tracking.closedFDs.count)
        }
    }

    @Test("cleanup never removes a replacement stage directory")
    func cleanupPreservesReplacedStage() throws {
        try withFixture { root in
            let file = root.appendingPathComponent("target")
            #expect(FileManager.default.createFile(atPath: file.path, contents: Data()))
            let item = try snapshot(of: file)
            let escapedStage = root.appendingPathComponent("escaped-cleanup-stage")
            let replacementStage = LockedBox<URL?>(nil)
            let tracking = TrackingSecureDeletionFileSystem()
            let didReplace = LockedBox(false)
            let hooks = SecureDeletionHooks(beforeStageCleanupBindingCheck: { stageName in
                guard !didReplace.value else { return }
                didReplace.withLock { $0 = true }
                let stage = root.appendingPathComponent(stageName)
                do {
                    try FileManager.default.moveItem(at: stage, to: escapedStage)
                    try FileManager.default.createDirectory(
                        at: stage,
                        withIntermediateDirectories: false,
                        attributes: [.posixPermissions: NSNumber(value: 0o700)]
                    )
                    replacementStage.withLock { $0 = stage }
                } catch {
                    Issue.record("could not arrange cleanup stage replacement: \(error)")
                }
            })

            let result = SecureDeletionExecutor(
                fileSystem: tracking,
                hooks: hooks
            ).execute(
                target: item.target,
                expectedSize: 0,
                expectedFingerprint: item.fingerprint,
                mode: .permanent
            )

            guard case .cleaned = result else {
                Issue.record("target deletion should remain a truthful success")
                return
            }
            let replacement = try #require(replacementStage.value)
            #expect(FileManager.default.fileExists(atPath: replacement.path))
            #expect(FileManager.default.fileExists(atPath: escapedStage.path))
            #expect(tracking.openedFDs.sorted() == tracking.closedFDs.sorted())
            #expect(tracking.openedFDs.count == tracking.closedFDs.count)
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

private func quarantineEntry(in root: URL, name: String) -> URL? {
    quarantineBundle(in: root)?.appendingPathComponent(name)
}

private func quarantineBundle(in root: URL) -> URL? {
    guard let stageName = stageNames(in: root).only else { return nil }
    let stage = root.appendingPathComponent(stageName)
    guard let quarantineName = (try? FileManager.default.contentsOfDirectory(atPath: stage.path))?
        .first(where: { $0.hasPrefix(".mac-cleaner-delete-") }) else {
        return nil
    }
    return stage.appendingPathComponent(quarantineName)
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

private func createRelativeFile(parentFD: Int32, name: String, contents: Data) throws {
    let fd = name.withCString {
        Darwin.openat(parentFD, $0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    }
    guard fd >= 0 else {
        throw POSIXTestError(operation: "openat", code: errno)
    }
    defer { _ = Darwin.close(fd) }
    try contents.withUnsafeBytes { rawBuffer in
        guard let baseAddress = rawBuffer.baseAddress else { return }
        var written = 0
        while written < rawBuffer.count {
            let count = Darwin.write(fd, baseAddress.advanced(by: written), rawBuffer.count - written)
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

    func createRegularFile(parentFD: Int32, name: String, contents: Data) throws {
        Issue.record("unexpected manifest write")
    }

    func openDirectory(parentFD: Int32, name: String) throws -> Int32 {
        Issue.record("unexpected relative directory open")
        return -1
    }

    func openEntry(parentFD: Int32, name: String, kind: FileObjectKind) throws -> Int32 {
        Issue.record("unexpected entry open")
        return -1
    }

    func linkCount(fd: Int32) throws -> UInt64 {
        Issue.record("unexpected link-count query")
        return 0
    }

    func allocatedBytes(fd: Int32) throws -> Int64 {
        Issue.record("unexpected allocation query")
        return 0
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

    func createRegularFile(parentFD: Int32, name: String, contents: Data) throws {
        try base.createRegularFile(parentFD: parentFD, name: name, contents: contents)
    }

    func openDirectory(parentFD: Int32, name: String) throws -> Int32 {
        throw SecureDeletionFileSystemError(operation: "openat", path: name, code: EACCES)
    }

    func openEntry(parentFD: Int32, name: String, kind: FileObjectKind) throws -> Int32 {
        let fd = try base.openEntry(parentFD: parentFD, name: name, kind: kind)
        locked { _openedFDs.append(fd) }
        return fd
    }

    func linkCount(fd: Int32) throws -> UInt64 {
        try base.linkCount(fd: fd)
    }

    func allocatedBytes(fd: Int32) throws -> Int64 {
        try base.allocatedBytes(fd: fd)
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
    private var targetIdentityCallCount = 0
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
        if name == "target" {
            let call = locked {
                targetIdentityCallCount += 1
                return targetIdentityCallCount
            }
            if call == 3 {
                throw SecureDeletionFileSystemError(
                    operation: "fstatat",
                    path: name,
                    code: injectedCode
                )
            }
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

    func createRegularFile(parentFD: Int32, name: String, contents: Data) throws {
        try base.createRegularFile(parentFD: parentFD, name: name, contents: contents)
    }

    func openDirectory(parentFD: Int32, name: String) throws -> Int32 {
        let fd = try base.openDirectory(parentFD: parentFD, name: name)
        locked { _openedFDs.append(fd) }
        return fd
    }

    func openEntry(parentFD: Int32, name: String, kind: FileObjectKind) throws -> Int32 {
        let fd = try base.openEntry(parentFD: parentFD, name: name, kind: kind)
        locked { _openedFDs.append(fd) }
        return fd
    }

    func linkCount(fd: Int32) throws -> UInt64 {
        try base.linkCount(fd: fd)
    }

    func allocatedBytes(fd: Int32) throws -> Int64 {
        try base.allocatedBytes(fd: fd)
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
    private let relativeOpenFailurePrefix: String?
    private let failingPostIsolationIdentityFor: String?
    private let afterFailingIsolationRename: (() -> Void)?
    private let lock = NSLock()
    private var _absoluteOpenPaths: [String] = []
    private var _openedFDs: [Int32] = []
    private var _closedFDs: [Int32] = []
    private var postIsolationIdentityFailureName: String?
    private var _didInjectPostIsolationIdentityFailure = false

    init(
        relativeOpenFailurePrefix: String? = nil,
        failingPostIsolationIdentityFor: String? = nil,
        afterFailingIsolationRename: (() -> Void)? = nil
    ) {
        self.relativeOpenFailurePrefix = relativeOpenFailurePrefix
        self.failingPostIsolationIdentityFor = failingPostIsolationIdentityFor
        self.afterFailingIsolationRename = afterFailingIsolationRename
    }

    var absoluteOpenPaths: [String] { locked { _absoluteOpenPaths } }
    var openedFDs: [Int32] { locked { _openedFDs } }
    var closedFDs: [Int32] { locked { _closedFDs } }
    var didInjectPostIsolationIdentityFailure: Bool {
        locked { _didInjectPostIsolationIdentityFailure }
    }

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
        let shouldFail = locked {
            guard name == postIsolationIdentityFailureName,
                  !_didInjectPostIsolationIdentityFailure else { return false }
            _didInjectPostIsolationIdentityFailure = true
            return true
        }
        if shouldFail {
            throw SecureDeletionFileSystemError(
                operation: "fstatat",
                path: name,
                code: EIO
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

    func createRegularFile(parentFD: Int32, name: String, contents: Data) throws {
        try base.createRegularFile(parentFD: parentFD, name: name, contents: contents)
    }

    func openDirectory(parentFD: Int32, name: String) throws -> Int32 {
        if let relativeOpenFailurePrefix, name.hasPrefix(relativeOpenFailurePrefix) {
            throw SecureDeletionFileSystemError(operation: "openat", path: name, code: EACCES)
        }
        let fd = try base.openDirectory(parentFD: parentFD, name: name)
        locked { _openedFDs.append(fd) }
        return fd
    }

    func openEntry(parentFD: Int32, name: String, kind: FileObjectKind) throws -> Int32 {
        let fd = try base.openEntry(parentFD: parentFD, name: name, kind: kind)
        locked { _openedFDs.append(fd) }
        return fd
    }

    func linkCount(fd: Int32) throws -> UInt64 {
        try base.linkCount(fd: fd)
    }

    func allocatedBytes(fd: Int32) throws -> Int64 {
        try base.allocatedBytes(fd: fd)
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
        if fromName == failingPostIsolationIdentityFor {
            locked { postIsolationIdentityFailureName = toName }
            afterFailingIsolationRename?()
        }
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
