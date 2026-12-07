import Foundation
import Darwin
import Testing
@testable import MacCleanerCore

@Suite("Deletion guard")
struct DeletionGuardTests {
    private func relativePath(from basePath: String, to targetPath: String) -> String {
        let base = URL(fileURLWithPath: basePath).standardizedFileURL.pathComponents
        let target = URL(fileURLWithPath: targetPath).standardizedFileURL.pathComponents
        var commonCount = 0
        while commonCount < base.count,
              commonCount < target.count,
              base[commonCount] == target[commonCount] {
            commonCount += 1
        }
        let upward = Array(repeating: "..", count: base.count - commonCount)
        return (upward + Array(target.dropFirst(commonCount))).joined(separator: "/")
    }

    private func makeGuard(
        allowedRoots: [String],
        identity: FileIdentity? = nil,
        exists: Bool = true,
        protectedExact: [String] = ["/", "/Users/test"],
        protectedSubtrees: [String] = ["/System", "/usr/bin", "/usr/lib", "/bin", "/sbin"]
    ) -> DeletionGuard {
        DeletionGuard(
            allowedRoots: allowedRoots,
            identityProvider: StubFileIdentityProvider(exists: exists, identity: identity),
            protectedExactPaths: protectedExact,
            protectedSubtrees: protectedSubtrees
        )
    }

    @Test("拒绝根目录和用户主目录")
    func rejectsBroadRoots() throws {
        let guardrail = makeGuard(allowedRoots: ["/Users/test/Library/Caches"])

        #expect(throws: DeletionGuardError.self) {
            try guardrail.validate(path: "/", expectedIdentity: nil)
        }
        #expect(throws: DeletionGuardError.self) {
            try guardrail.validate(path: "/Users/test", expectedIdentity: nil)
        }
    }

    @Test("目标不存在时拒绝")
    func rejectsMissingTarget() throws {
        let guardrail = makeGuard(
            allowedRoots: ["/tmp/mac-cleaner-tests"],
            exists: false
        )
        #expect(throws: DeletionGuardError.targetMissing) {
            try guardrail.validate(path: "/tmp/mac-cleaner-tests/gone", expectedIdentity: nil)
        }
    }

    @Test("拒绝扫描后 inode 已变化的目标")
    func rejectsChangedIdentity() throws {
        let old = FileIdentity(device: 1, inode: 10, kind: .regularFile)
        let current = FileIdentity(device: 1, inode: 11, kind: .regularFile)
        let guardrail = DeletionGuard(
            allowedRoots: ["/tmp/mac-cleaner-tests"],
            identityProvider: StubFileIdentityProvider(identity: current),
            protectedExactPaths: ["/"],
            protectedSubtrees: ["/System", "/usr/bin", "/usr/lib", "/bin", "/sbin"]
        )

        #expect(throws: DeletionGuardError.identityChanged) {
            try guardrail.validate(
                path: "/tmp/mac-cleaner-tests/cache.bin",
                expectedIdentity: old
            )
        }
    }

    @Test("拒绝最终路径为符号链接")
    func rejectsSymbolicLink() throws {
        let guardrail = DeletionGuard(
            allowedRoots: ["/tmp/mac-cleaner-tests"],
            identityProvider: StubFileIdentityProvider(
                identity: FileIdentity(device: 1, inode: 10, kind: .symbolicLink)
            ),
            protectedExactPaths: ["/"],
            protectedSubtrees: ["/System", "/usr/bin", "/usr/lib", "/bin", "/sbin"]
        )

        #expect(throws: DeletionGuardError.symbolicLink) {
            try guardrail.validate(
                path: "/tmp/mac-cleaner-tests/link",
                expectedIdentity: nil
            )
        }
    }

    @Test("身份缺失时拒绝执行")
    func rejectsUnavailableIdentity() throws {
        let current = FileIdentity(device: 1, inode: 10, kind: .regularFile)
        let guardrail = DeletionGuard(
            allowedRoots: ["/tmp/mac-cleaner-tests"],
            identityProvider: StubFileIdentityProvider(identity: current),
            protectedExactPaths: ["/"],
            protectedSubtrees: ["/System"]
        )
        #expect(throws: DeletionGuardError.identityUnavailable) {
            try guardrail.validate(
                path: "/tmp/mac-cleaner-tests/cache.bin",
                expectedIdentity: nil
            )
        }
    }

    @Test("超出允许根目录时拒绝")
    func rejectsOutsideAllowedRoots() throws {
        let current = FileIdentity(device: 1, inode: 10, kind: .regularFile)
        let guardrail = DeletionGuard(
            allowedRoots: ["/tmp/mac-cleaner-tests/allowed"],
            identityProvider: StubFileIdentityProvider(identity: current),
            protectedExactPaths: ["/"],
            protectedSubtrees: ["/System"]
        )
        #expect(throws: DeletionGuardError.outsideAllowedRoots) {
            try guardrail.validate(
                path: "/tmp/mac-cleaner-tests/elsewhere/cache.bin",
                expectedIdentity: current
            )
        }
    }

    @Test("路径组件边界：相邻目录不命中允许根")
    func componentBoundary() throws {
        let current = FileIdentity(device: 1, inode: 10, kind: .regularFile)
        let guardrail = DeletionGuard(
            allowedRoots: ["/Users/a/Library/Caches"],
            identityProvider: StubFileIdentityProvider(identity: current),
            protectedExactPaths: ["/"],
            protectedSubtrees: ["/System"]
        )
        // /Users/a/Library/Caches2 不能命中 /Users/a/Library/Caches
        #expect(throws: DeletionGuardError.outsideAllowedRoots) {
            try guardrail.validate(
                path: "/Users/a/Library/Caches2/x",
                expectedIdentity: current
            )
        }
    }

    @Test("合法目标通过验证并返回身份")
    func allowsValidTarget() throws {
        let identity = FileIdentity(device: 1, inode: 10, kind: .regularFile)
        let guardrail = DeletionGuard(
            allowedRoots: ["/tmp/mac-cleaner-tests"],
            identityProvider: StubFileIdentityProvider(identity: identity),
            protectedExactPaths: ["/"],
            protectedSubtrees: ["/System"]
        )
        let result = try guardrail.validate(
            path: "/tmp/mac-cleaner-tests/cache.bin",
            expectedIdentity: identity
        )
        #expect(result == identity)
    }

    @Test("validatedTarget 返回解析符号链接父目录后的规范化路径")
    func validatedTargetReturnsCanonicalPath() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory
            .appendingPathComponent("guard-canonical-\(UUID().uuidString)")
            .path
        let real = (base as NSString).appendingPathComponent("real")
        try fm.createDirectory(atPath: real, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: base) }
        let file = (real as NSString).appendingPathComponent("cache.bin")
        fm.createFile(atPath: file, contents: Data(count: 8))
        let alias = (base as NSString).appendingPathComponent("alias")
        try fm.createSymbolicLink(atPath: alias, withDestinationPath: real)

        let provider = POSIXFileIdentityProvider()
        let identity = try provider.identity(at: file)
        let guardrail = DeletionGuard(
            allowedRoots: [real],
            identityProvider: provider,
            protectedExactPaths: ["/"],
            protectedSubtrees: ["/System"]
        )

        let target = try guardrail.validatedTarget(
            path: (alias as NSString).appendingPathComponent("cache.bin"),
            expectedIdentity: identity
        )
        #expect(target.identity == identity)
        let canonicalParent = provider.resolvedPath(real)
        #expect(target.canonicalParentPath == canonicalParent)
        #expect(target.finalComponent == "cache.bin")
        // canonicalPath 只能由解析后的父目录与未跟随的最终组件构造。
        #expect(target.canonicalPath == (canonicalParent as NSString).appendingPathComponent("cache.bin"))
        #expect(!target.canonicalPath.contains("/alias/"))
    }

    @Test("validatedTarget 保留内部双斜线后的 raw final component")
    func descriptorTargetSupportsInternalDoubleSlash() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory
            .appendingPathComponent("guard-double-slash-\(UUID().uuidString)")
        let parent = base.appendingPathComponent("parent")
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let component = "double.cache"
        let file = parent.appendingPathComponent(component)
        #expect(fm.createFile(atPath: file.path, contents: Data(count: 1)))

        let provider = POSIXFileIdentityProvider()
        let identity = try provider.identity(at: file.path)
        let guardrail = DeletionGuard(
            allowedRoots: [base.path],
            identityProvider: provider,
            protectedExactPaths: [],
            protectedSubtrees: []
        )
        let rawPath = parent.path + "//" + component

        let target = try guardrail.validatedTarget(path: rawPath, expectedIdentity: identity)
        let canonicalRoot = provider.resolvedPath(base.path)
        let canonicalParent = provider.resolvedPath(parent.path)
        #expect(Array(target.finalComponent.utf8) == Array(component.utf8))
        #expect(target.canonicalParentPath == canonicalParent)
        #expect(target.canonicalPath == (canonicalParent as NSString).appendingPathComponent(component))
        #expect(target.canonicalPath.hasPrefix(canonicalRoot + "/"))
        #expect(!target.canonicalPath.contains("//"))
    }

    @Test("validatedTarget 按 cwd 解析无前导斜线的 relative path")
    func descriptorTargetSupportsRelativePath() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory
            .appendingPathComponent("guard-relative-\(UUID().uuidString)")
        let parent = base.appendingPathComponent("parent")
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let component = "relative.cache"
        let file = parent.appendingPathComponent(component)
        #expect(fm.createFile(atPath: file.path, contents: Data(count: 1)))
        let rawPath = relativePath(from: fm.currentDirectoryPath, to: file.path)
        #expect(!rawPath.hasPrefix("/"))

        let provider = POSIXFileIdentityProvider()
        let identity = try provider.identity(at: file.path)
        let guardrail = DeletionGuard(
            allowedRoots: [base.path],
            identityProvider: provider,
            protectedExactPaths: [],
            protectedSubtrees: []
        )

        let target = try guardrail.validatedTarget(path: rawPath, expectedIdentity: identity)
        let canonicalRoot = provider.resolvedPath(base.path)
        let canonicalParent = provider.resolvedPath(parent.path)
        #expect(Array(target.finalComponent.utf8) == Array(component.utf8))
        #expect(target.canonicalParentPath == canonicalParent)
        #expect(target.canonicalPath == (canonicalParent as NSString).appendingPathComponent(component))
        #expect(target.canonicalPath.hasPrefix(canonicalRoot + "/"))
    }

    @Test("validatedTarget 保留 composed 与 decomposed Unicode 的 raw UTF-8")
    func descriptorTargetPreservesUnicodeFinalComponents() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory
            .appendingPathComponent("guard-unicode-\(UUID().uuidString)")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let provider = POSIXFileIdentityProvider()
        let canonicalRoot = provider.resolvedPath(base.path)
        let components = ["caf\u{00E9}.cache", "cafe\u{0301}.cache"]

        for (index, component) in components.enumerated() {
            let parent = base.appendingPathComponent("case-\(index)")
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            // 直接字符串拼接，避免 URL 构造器在调用 guard 前改写 Unicode 形式。
            let rawPath = parent.path + "/" + component
            #expect(fm.createFile(atPath: rawPath, contents: Data(count: 1)))
            let identity = try provider.identity(at: rawPath)
            let guardrail = DeletionGuard(
                allowedRoots: [base.path],
                identityProvider: provider,
                protectedExactPaths: [],
                protectedSubtrees: []
            )

            let target = try guardrail.validatedTarget(path: rawPath, expectedIdentity: identity)
            let canonicalParent = provider.resolvedPath(parent.path)
            #expect(Array(target.finalComponent.utf8) == Array(component.utf8))
            #expect(target.canonicalParentPath == canonicalParent)
            #expect(target.canonicalPath == (canonicalParent as NSString).appendingPathComponent(component))
            #expect(target.canonicalPath.hasPrefix(canonicalRoot + "/"))
        }
    }

    @Test("validatedTarget 解析 parent symlink 但拒绝真实 final symlink")
    func rejectsRealFinalSymlinkWithoutFollowingIt() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory
            .appendingPathComponent("guard-final-symlink-\(UUID().uuidString)")
        let realParent = base.appendingPathComponent("real")
        try fm.createDirectory(at: realParent, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let regular = realParent.appendingPathComponent("regular.cache")
        #expect(fm.createFile(atPath: regular.path, contents: Data(count: 1)))
        let finalLink = realParent.appendingPathComponent("linked.cache")
        try fm.createSymbolicLink(atPath: finalLink.path, withDestinationPath: regular.path)
        let parentLink = base.appendingPathComponent("alias")
        try fm.createSymbolicLink(atPath: parentLink.path, withDestinationPath: realParent.path)

        let provider = POSIXFileIdentityProvider()
        let regularIdentity = try provider.identity(at: regular.path)
        let guardrail = DeletionGuard(
            allowedRoots: [realParent.path],
            identityProvider: provider,
            protectedExactPaths: [],
            protectedSubtrees: []
        )
        let aliasedFinalLink = parentLink.appendingPathComponent("linked.cache").path

        #expect(throws: DeletionGuardError.symbolicLink) {
            try guardrail.validatedTarget(
                path: aliasedFinalLink,
                expectedIdentity: regularIdentity
            )
        }
        var status = stat()
        #expect(lstat(finalLink.path, &status) == 0)
        #expect((status.st_mode & S_IFMT) == S_IFLNK)
        #expect(lstat(parentLink.path, &status) == 0)
        #expect((status.st_mode & S_IFMT) == S_IFLNK)
        #expect(fm.fileExists(atPath: regular.path))
        #expect(fm.fileExists(atPath: finalLink.path))
    }

    @Test("validatedTarget 拒绝不适合 descriptor 操作的最终语法组件", arguments: [
        "",
        "/",
        "/tmp/mac-cleaner-tests/",
        "/tmp/mac-cleaner-tests/./",
        "/tmp/mac-cleaner-tests/../",
        "/tmp/mac-cleaner-tests/.",
        "/tmp/mac-cleaner-tests/..",
        "/tmp/mac-cleaner-tests/bad\0name",
    ])
    func rejectsInvalidFinalComponent(path: String) throws {
        let identity = FileIdentity(device: 1, inode: 10, kind: .regularFile)
        let provider = RecordingFileIdentityProvider(
            wrapping: StubFileIdentityProvider(identity: identity)
        )
        let guardrail = DeletionGuard(
            allowedRoots: ["/tmp/mac-cleaner-tests"],
            identityProvider: provider,
            protectedExactPaths: ["/"],
            protectedSubtrees: ["/System"]
        )
        provider.resetTargetOperationCounts()

        #expect(throws: DeletionGuardError.invalidFinalComponent) {
            try guardrail.validatedTarget(path: path, expectedIdentity: identity)
        }
        #expect(provider.existsCallCount == 0)
        #expect(provider.canonicalParentCallCount == 0)
        #expect(provider.identityCallCount == 0)
    }

    @Test("删除内容指纹可构造并按值比较")
    func deletionContentFingerprintIsValueType() {
        let fingerprint = DeletionContentFingerprint(
            modificationNanoseconds: 123,
            logicalSize: 456
        )

        #expect(fingerprint == DeletionContentFingerprint(
            modificationNanoseconds: 123,
            logicalSize: 456
        ))
        #expect(fingerprint.modificationNanoseconds == 123)
        #expect(fingerprint.logicalSize == 456)
    }
}
