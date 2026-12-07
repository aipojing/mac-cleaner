import Foundation
import Testing
@testable import MacCleanerCore

/// M3 开发者缓存修正：路径、粒度与删除允许根（A3.1、A3.8–A3.10）。
@Suite("DeveloperCaches 路径与粒度修正")
struct DeveloperCachesCorrectionTests {
    private func scan(_ home: TemporaryHome) async throws -> ScanResult {
        let module = DeveloperCachesModule(homeDirectory: home.url, homebrewCellarPaths: [])
        return try await module.scan(context: moduleScanContext(for: module))
    }

    /// 用模块的删除策略构造 guard，校验真实存在的目录。
    private func guardRejects(_ path: String, home: TemporaryHome) throws -> DeletionGuardError? {
        let provider = POSIXFileIdentityProvider()
        let policy = DeletionPolicyCatalog(home: home.path).policy(for: .developerCaches)
        let guardrail = DeletionGuard(
            allowedRoots: policy.allowedRoots,
            identityProvider: provider,
            protectedExactPaths: policy.protectedExactPaths,
            protectedSubtrees: policy.protectedSubtrees
        )
        let identity = try provider.identity(at: path)
        do {
            _ = try guardrail.validate(path: path, expectedIdentity: identity)
            return nil
        } catch let error as DeletionGuardError {
            return error
        }
    }

    // MARK: - A3.1 pnpm

    @Test("A3.1 pnpm 只产出 store 条目，global 被 DeletionGuard 拒绝")
    func pnpmOnlyStore() async throws {
        let home = try TemporaryHome.fixture(files: [
            "Library/pnpm/store/v3/files/00/blob": "store",
            "Library/pnpm/global/5/node_modules/x/index.js": "global",
            "Library/pnpm/pnpm": "binary",
        ])
        defer { home.remove() }

        let result = try await scan(home)
        let pnpmPaths = result.items.filter { $0.subcategory == "pnpm" }.map(\.path)

        #expect(pnpmPaths == [home.path("Library/pnpm/store")])
        #expect(try guardRejects(home.path("Library/pnpm/global"), home: home) == .outsideAllowedRoots)
        #expect(try guardRejects(home.path("Library/pnpm"), home: home) == .outsideAllowedRoots)
        #expect(try guardRejects(home.path("Library/pnpm/store"), home: home) == nil)
    }

    @Test("A3.1 ~/.local/share/pnpm/store 同样产出条目并在允许根内")
    func pnpmXDGStore() async throws {
        let home = try TemporaryHome.fixture(files: [
            ".local/share/pnpm/store/v3/files/00/blob": "store",
            ".local/share/pnpm/global/5/x.js": "global",
        ])
        defer { home.remove() }

        let module = DeveloperCachesModule(homeDirectory: home.url, homebrewCellarPaths: [])
        let result = try await module.scan(context: moduleScanContext(for: module))
        let pnpmPaths = result.items.filter { $0.subcategory == "pnpm" }.map(\.path)

        #expect(module.isAvailable())
        #expect(pnpmPaths == [home.path(".local/share/pnpm/store")])
        #expect(module.directorySizeRoots.contains(home.path(".local/share/pnpm/store")))
        #expect(!module.directorySizeRoots.contains(home.path("Library/pnpm")))
        #expect(try guardRejects(home.path(".local/share/pnpm/store"), home: home) == nil)
        #expect(try guardRejects(home.path(".local/share/pnpm/global"), home: home) == .outsideAllowedRoots)
    }

    // MARK: - A3.8 pub

    @Test("A3.8 ~/.pub-cache 只列 hosted、hosted-hashes、git；bin 与 global_packages 不列且被拒绝")
    func pubCacheGranularity() async throws {
        let home = try TemporaryHome.fixture(files: [
            ".pub-cache/hosted/pub.dev/http-1.0.0/lib/a.dart": "hosted",
            ".pub-cache/hosted-hashes/pub.dev/http-1.0.0.sha256": "hash",
            ".pub-cache/git/cache/repo/HEAD": "git",
            ".pub-cache/bin/fvm": "bin",
            ".pub-cache/global_packages/fvm/pubspec.lock": "global",
        ])
        defer { home.remove() }

        let result = try await scan(home)
        let pubPaths = result.items.filter { $0.subcategory == "pub" }.map(\.path).sorted()

        #expect(pubPaths == [
            home.path(".pub-cache/git"),
            home.path(".pub-cache/hosted"),
            home.path(".pub-cache/hosted-hashes"),
        ])
        #expect(try guardRejects(home.path(".pub-cache/bin"), home: home) == .outsideAllowedRoots)
        #expect(try guardRejects(home.path(".pub-cache/global_packages"), home: home) == .outsideAllowedRoots)
        #expect(try guardRejects(home.path(".pub-cache"), home: home) == .outsideAllowedRoots)
        #expect(try guardRejects(home.path(".pub-cache/hosted"), home: home) == nil)
    }

    // MARK: - A3.9 CocoaPods

    @Test("A3.9 ~/.cocoapods 只产出 repos 一条")
    func cocoaPodsOnlyRepos() async throws {
        let home = try TemporaryHome.fixture(files: [
            ".cocoapods/repos/trunk/Specs/a.json": "spec",
            ".cocoapods/config.yaml": "config",
            ".cocoapods/other/x": "other",
        ])
        defer { home.remove() }

        let result = try await scan(home)
        let podPaths = result.items.filter { $0.subcategory == "cocoapods" }.map(\.path)

        #expect(podPaths == [home.path(".cocoapods/repos")])
        #expect(try guardRejects(home.path(".cocoapods/other"), home: home) == .outsideAllowedRoots)
        #expect(try guardRejects(home.path(".cocoapods/repos"), home: home) == nil)
    }

    @Test("A3.9 ~/.m2/repository 保持整目录一条")
    func mavenRepositoryUnchanged() async throws {
        let home = try TemporaryHome.fixture(files: [".m2/repository/org/x/1.0/x.jar": "jar"])
        defer { home.remove() }

        let result = try await scan(home)

        #expect(result.items.filter { $0.subcategory == "maven" }.map(\.path) == [home.path(".m2/repository")])
    }

    // MARK: - A3.10 uv

    @Test("A3.10 ~/.cache/uv 存在时产出一条 subcategory 为 uv 的条目")
    func uvCache() async throws {
        let home = try TemporaryHome.fixture(files: [".cache/uv/wheels-v1/a.whl": "wheel"])
        defer { home.remove() }

        let module = DeveloperCachesModule(homeDirectory: home.url, homebrewCellarPaths: [])
        let result = try await module.scan(context: moduleScanContext(for: module))
        let uvItems = result.items.filter { $0.subcategory == "uv" }

        #expect(module.isAvailable())
        #expect(uvItems.map(\.path) == [home.path(".cache/uv")])
        #expect(uvItems.first?.evidenceTags.contains("uv") == true)
        #expect(module.directorySizeRoots.contains(home.path(".cache/uv")))
        #expect(try guardRejects(home.path(".cache/uv"), home: home) == nil)
    }
}
