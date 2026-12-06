import Foundation
import Testing
@testable import MacCleanerCore

/// 项目构建产物扫描根配置（A1.21、A1.22）。
@Suite("Project root store")
struct ProjectRootStoreTests {
    private func makeHome() throws -> String {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return ProjectRootValidator.canonical(base.path)
    }

    private func mkdir(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    @Test("A1.21 没有配置文件时扫描根为主目录")
    func defaultsToHome() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let store = ProjectRootStore(home: home)
        let resolution = store.effectiveRoots()
        #expect(resolution.roots == [home])
        #expect(resolution.issues.isEmpty)
    }

    @Test("A1.21 空数组配置同样使用主目录")
    func emptyConfigDefaultsToHome() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let store = ProjectRootStore(home: home)
        try store.save([])
        #expect(store.effectiveRoots().roots == [home])
    }

    @Test("A1.21 配置 [A, A/sub, B] 时实际遍历根为 A 与 B")
    func nestedRootsCollapse() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let a = home + "/work/A"
        let b = home + "/work/B"
        try mkdir(a + "/sub")
        try mkdir(b)
        let store = ProjectRootStore(home: home)
        try store.save([a, a + "/sub", b])

        #expect(store.load() == [a, a + "/sub", b])
        #expect(store.effectiveRoots().roots == [a, b])
    }

    @Test("A1.22 非法根被丢弃并各记一条 issue，其余照常")
    func invalidRootsDropped() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let b = home + "/work/B"
        let libraryChild = home + "/Library/x"
        try mkdir(b)
        try mkdir(libraryChild)
        let invalid = ["/", libraryChild, home + "/does-not-exist", "relative/path", "/usr/local", "/System"]
        let store = ProjectRootStore(home: home)
        try store.save(invalid + [b])

        let resolution = store.effectiveRoots()
        #expect(resolution.roots == [b])
        #expect(resolution.issues.count == invalid.count)
        #expect(Set(resolution.issues.map(\.path)) == Set(invalid))
        #expect(resolution.issues.allSatisfy { $0.reason == .invalidScanRoot })
    }

    @Test("A1.22 指向文件的根被丢弃")
    func fileRootDropped() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let file = home + "/file.txt"
        FileManager.default.createFile(atPath: file, contents: Data())
        let resolution = ProjectRootValidator.resolve([file], home: home)
        #expect(resolution.roots.isEmpty)
        #expect(resolution.issues.count == 1)
    }

    @Test("A1.23 覆盖根只用于本次运行，不写配置文件")
    func overridesDoNotPersist() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let a = home + "/A"
        try mkdir(a)
        let store = ProjectRootStore(home: home)
        #expect(store.effectiveRoots(overrides: [a]).roots == [a])
        #expect(!FileManager.default.fileExists(atPath: store.storePath))
    }

    @Test("配置文件损坏时回退主目录并记录读取失败")
    func corruptConfigFallsBack() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let store = ProjectRootStore(home: home)
        try mkdir((store.storePath as NSString).deletingLastPathComponent)
        try Data("{not json".utf8).write(to: URL(fileURLWithPath: store.storePath))
        let resolution = store.effectiveRoots()
        #expect(resolution.roots == [home])
        #expect(resolution.issues.map(\.reason) == [.readFailed])
    }

    @Test("默认配置路径位于 Application Support/MacCleaner")
    func defaultStorePath() {
        #expect(ProjectRootStore(home: "/Users/x").storePath
            == "/Users/x/Library/Application Support/MacCleaner/project-roots.json")
    }
}
