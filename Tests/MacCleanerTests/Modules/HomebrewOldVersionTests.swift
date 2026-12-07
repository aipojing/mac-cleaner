import Foundation
import Testing
@testable import MacCleanerCore

/// M3 Homebrew 旧版本：以 `<prefix>/opt/<formula>` 指向的版本为在用版本（A3.4、A3.5）。
@Suite("Homebrew 旧版本判定")
struct HomebrewOldVersionTests {
    /// `<tmp>/prefix/Cellar/foo/{versions}`，可选 `<tmp>/prefix/opt/foo -> ../Cellar/foo/<target>`。
    private func makePrefix(versions: [String], optTarget: String?) throws -> TemporaryHome {
        var files: [String: String] = [:]
        for version in versions {
            files["prefix/Cellar/foo/\(version)/bin/foo"] = "foo \(version)"
        }
        let home = try TemporaryHome.fixture(files: files)
        if let optTarget {
            try FileManager.default.createDirectory(
                atPath: home.path("prefix/opt"), withIntermediateDirectories: true
            )
            try FileManager.default.createSymbolicLink(
                atPath: home.path("prefix/opt/foo"),
                withDestinationPath: "../Cellar/foo/\(optTarget)"
            )
        }
        return home
    }

    private func homebrewCandidates(_ home: TemporaryHome) async throws -> (roots: [String], items: [String]) {
        let module = DeveloperCachesModule(
            homeDirectory: home.url,
            homebrewCellarPaths: [home.path("prefix/Cellar")]
        )
        let result = try await module.scan(context: moduleScanContext(for: module))
        let cellar = home.path("prefix/Cellar")
        let items = result.items.filter { $0.subcategory == "homebrew" }.map(\.path).sorted()
        let roots = module.directorySizeRoots.filter { $0.hasPrefix(cellar) }.sorted()
        return (roots, items)
    }

    @Test("A3.4 opt/foo 指向 1.10 时候选为 1.9 与 2.0，不含 1.10")
    func optLinkMarksVersionInUse() async throws {
        let home = try makePrefix(versions: ["1.9", "1.10", "2.0"], optTarget: "1.10")
        defer { home.remove() }

        let candidates = try await homebrewCandidates(home)
        let expected = [home.path("prefix/Cellar/foo/1.9"), home.path("prefix/Cellar/foo/2.0")]

        #expect(candidates.items == expected)
        #expect(candidates.roots == expected)
    }

    @Test("A3.5 opt/foo 不存在时公式 foo 不产出任何候选")
    func missingOptLinkProducesNoCandidates() async throws {
        let home = try makePrefix(versions: ["1.9", "1.10", "2.0"], optTarget: nil)
        defer { home.remove() }

        let candidates = try await homebrewCandidates(home)

        #expect(candidates.items.isEmpty)
        #expect(candidates.roots.isEmpty)
    }

    @Test("A3.5 opt/foo 无法解析（悬空链接）时公式 foo 不产出任何候选")
    func danglingOptLinkProducesNoCandidates() async throws {
        let home = try makePrefix(versions: ["1.9", "2.0"], optTarget: "3.0")
        defer { home.remove() }

        let candidates = try await homebrewCandidates(home)

        #expect(candidates.items.isEmpty)
        #expect(candidates.roots.isEmpty)
    }
}
