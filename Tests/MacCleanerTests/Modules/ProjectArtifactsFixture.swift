import Foundation
@testable import MacCleanerCore

/// 项目构建产物测试夹具：临时目录下的项目树，路径均为 realpath 形式
/// （与 fts 输出、删除 guard 的规范路径一致）。
struct ProjectArtifactsFixture {
    let root: String

    static let smallArtifactThreshold: Int64 = 64 * 1024
    static let smallIncrementalThreshold: Int64 = 512 * 1024

    static func make() throws -> ProjectArtifactsFixture {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("pam-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return ProjectArtifactsFixture(root: ProjectRootValidator.canonical(base.path))
    }

    func path(_ relative: String) -> String {
        (root as NSString).appendingPathComponent(relative)
    }

    func mkdir(_ relative: String) throws {
        try FileManager.default.createDirectory(atPath: path(relative), withIntermediateDirectories: true)
    }

    /// 写入真实数据（非稀疏），使 st_blocks 计入占用。
    func write(_ relative: String, bytes: Int = 8) throws {
        let full = path(relative)
        try FileManager.default.createDirectory(
            atPath: (full as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try Data(repeating: 0xAB, count: bytes).write(to: URL(fileURLWithPath: full))
    }

    func setModificationDate(_ relative: String, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path(relative))
    }

    func exists(_ relative: String) -> Bool {
        FileManager.default.fileExists(atPath: path(relative))
    }

    func remove() {
        // 恢复可能被测试去掉的权限，保证能完整删除
        if let enumerator = FileManager.default.enumerator(atPath: root) {
            for case let relative as String in enumerator {
                chmod(path(relative), 0o755)
            }
        }
        try? FileManager.default.removeItem(atPath: root)
    }

    /// 带小阈值的模块：扫描根固定为夹具根（或指定根）。
    func module(
        roots: [String]? = nil,
        minimumArtifactSize: Int64 = smallArtifactThreshold,
        minimumIncrementalSize: Int64 = smallIncrementalThreshold,
        now: Date = Date()
    ) -> ProjectArtifactsModule {
        ProjectArtifactsModule(
            homeDirectory: URL(fileURLWithPath: root),
            rootOverrides: roots ?? [root],
            minimumArtifactSize: minimumArtifactSize,
            minimumIncrementalSize: minimumIncrementalSize,
            now: { now }
        )
    }

    /// 创建一个 cargo 项目：Cargo.toml + target/debug/deps 数据。
    func makeCargoProject(_ name: String, targetBytes: Int = 128 * 1024) throws {
        try write("\(name)/Cargo.toml")
        try write("\(name)/target/debug/deps/libx.rlib", bytes: targetBytes)
    }

    /// 创建一个 node 项目：package.json + node_modules 数据。
    func makeNodeProject(_ name: String, bytes: Int = 128 * 1024) throws {
        try write("\(name)/package.json")
        try write("\(name)/node_modules/pkg/index.js", bytes: bytes)
    }

    /// 把项目的清单文件与产物目录活动时间统一设为 `date`。
    func setActivity(project: String, manifest: String, artifact: String, date: Date) throws {
        try setModificationDate("\(project)/\(manifest)", date)
        try setModificationDate("\(project)/\(artifact)", date)
    }
}
