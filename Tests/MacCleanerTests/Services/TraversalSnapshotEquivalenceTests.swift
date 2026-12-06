import Darwin
import Foundation
import Testing
@testable import MacCleanerCore

/// M4 正确性保护（A4.1、A4.5）：遍历热路径重写前后，同一棵合成小树的快照必须逐项一致。
///
/// 期望值是在重写前的实现（提交 d39b4ee 之上）跑出来后固化的，不是按新实现推算的。
/// 夹具含硬链接（同目录与跨目录）、符号链接（指向目录、悬空）、不可读子目录（两层）、
/// FIFO、空目录、空文件和非 ASCII 名称。大小按 APFS 4 KB 分配块计算。
@Suite("遍历快照等价性", .serialized)
struct TraversalSnapshotEquivalenceTests {
    // MARK: - 期望值（改动前实现的输出）

    /// `<相对路径> <allocatedBytes> <entryCount> <completed>`，按路径排序；根为 "."。
    static let expectedDirectories: [String] = [
        ". 110592 15 false",
        "a 12288 5 true",
        "a/b 4096 2 true",
        "c 12288 3 true",
        "café 77824 2 true",
        "café/深 77824 2 true",
        "d 8192 2 false",
        "d/locked2 0 0 false",
        "e 0 1 true",
        "locked 0 0 false",
    ]

    /// 默认记账模式下目录身份：`<相对路径>`，按路径排序。
    static let expectedDirectoryIdentities: [String] = [
        ".",
        "a",
        "a/b",
        "c",
        "café",
        "café/深",
        "d",
        "d/locked2",
        "e",
        "locked",
    ]

    /// `residualPhysicalObjects` 模式的对象记录：`<相对路径> <allocatedBytes> <linkCount>`，按遍历顺序。
    static let expectedObjectRecords: [String] = [
        "a/one-link.bin 8192 2",
        "a/c-link 0 1",
        "a/one.bin 8192 2",
        "a/b/two.bin 4096 2",
        "a/b/empty 0 1",
        "café/深/top-link.bin 73728 2",
        "café/深/日本語.txt 4096 1",
        "top.bin 73728 2",
        "c/dangling 0 1",
        "c/two-link.bin 4096 2",
        "c/three.bin 12288 1",
        "d/four.bin 8192 1",
    ]

    /// `residualPhysicalObjects` 模式的全部身份：`<相对路径> <kind>`，按路径排序。
    static let expectedResidualIdentities: [String] = [
        ". directory",
        "a directory",
        "a/b directory",
        "a/b/empty regularFile",
        "a/b/two.bin regularFile",
        "a/c-link symbolicLink",
        "a/one-link.bin regularFile",
        "a/one.bin regularFile",
        "c directory",
        "c/dangling symbolicLink",
        "c/three.bin regularFile",
        "c/two-link.bin regularFile",
        "café directory",
        "café/深 directory",
        "café/深/top-link.bin regularFile",
        "café/深/日本語.txt regularFile",
        "d directory",
        "d/four.bin regularFile",
        "d/locked2 directory",
        "e directory",
        "e/pipe other",
        "locked directory",
        "top.bin regularFile",
    ]

    static let expectedVisitedEntryCount = 25

    /// 回退测量（`DiskScanner.directorySizeAsync`）对根的结果。
    static let expectedFallbackRootBytes: Int64 = 110_592

    // MARK: - 测试

    @Test("A4.1 默认模式：每个目录的 allocatedBytes、entryCount、completed 与改动前一致")
    func defaultModeDirectoriesMatchBaseline() async throws {
        try await withEquivalenceFixture { root in
            let snapshot = try await TraversalSnapshotBuilder(
                executor: FileTraversalExecutor(maxConcurrentJobs: 1)
            ).build(root: root)
            #expect(directoryLines(snapshot, root: root) == Self.expectedDirectories)
            #expect(snapshot.visitedEntryCount == Self.expectedVisitedEntryCount)
        }
    }

    @Test("A4.5 默认模式：目录身份齐全，且与 lstat 一致")
    func defaultModeDirectoryIdentitiesMatchBaseline() async throws {
        try await withEquivalenceFixture { root in
            let snapshot = try await TraversalSnapshotBuilder(
                executor: FileTraversalExecutor(maxConcurrentJobs: 1)
            ).build(root: root)
            let directoryIdentities = snapshot.identities.filter { $0.value.kind == .directory }
            let lines = directoryIdentities.keys.map { relative($0, root: root) }.sorted()
            #expect(lines == Self.expectedDirectoryIdentities)
            for (path, identity) in directoryIdentities {
                #expect(identity == lstatIdentity(path, kind: .directory), "\(path)")
            }
        }
    }

    @Test("A4.5 默认模式：identities 只含目录路径")
    func defaultModeIdentitiesContainOnlyDirectories() async throws {
        try await withEquivalenceFixture { root in
            let snapshot = try await TraversalSnapshotBuilder(
                executor: FileTraversalExecutor(maxConcurrentJobs: 1)
            ).build(root: root)
            let nonDirectories = snapshot.identities
                .filter { $0.value.kind != .directory }
                .keys.map { relative($0, root: root) }
                .sorted()
            #expect(nonDirectories.isEmpty)
            let lines = snapshot.identities.keys.map { relative($0, root: root) }.sorted()
            #expect(lines == Self.expectedDirectoryIdentities)
        }
    }

    @Test("A4.5 residualPhysicalObjects 模式输出与改动前逐字段一致")
    func residualModeMatchesBaseline() async throws {
        try await withEquivalenceFixture { root in
            let snapshot = try await TraversalSnapshotBuilder(
                executor: FileTraversalExecutor(maxConcurrentJobs: 1),
                objectAccounting: .residualPhysicalObjects
            ).build(root: root)
            #expect(snapshot.objectAccountingEnabled)
            #expect(directoryLines(snapshot, root: root) == Self.expectedDirectories)
            #expect(snapshot.visitedEntryCount == Self.expectedVisitedEntryCount)
            let records = snapshot.objectRecords.map {
                "\(relative($0.path, root: root)) \($0.allocatedBytes) \($0.linkCount)"
            }
            #expect(records == Self.expectedObjectRecords)
            for record in snapshot.objectRecords {
                var value = stat()
                #expect(lstat(record.path, &value) == 0)
                #expect(record.device == UInt64(value.st_dev))
                #expect(record.inode == UInt64(value.st_ino))
            }
            let identities = snapshot.identities
                .map { "\(relative($0.key, root: root)) \($0.value.kind)" }
                .sorted()
            #expect(identities == Self.expectedResidualIdentities)
            for (path, identity) in snapshot.identities {
                #expect(identity == lstatIdentity(path, kind: identity.kind), "\(path)")
            }
        }
    }

    @Test("A4.1 回退测量：根目录大小与改动前一致")
    func fallbackRootSizeMatchesBaseline() async throws {
        try await withEquivalenceFixture { root in
            let scanner = DiskScanner(executor: FileTraversalExecutor(maxConcurrentJobs: 1))
            let size = await scanner.directorySizeAsync(at: root)
            #expect(size == Self.expectedFallbackRootBytes)
        }
    }

    // MARK: - 夹具

    private func withEquivalenceFixture(_ body: (String) async throws -> Void) async throws {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("TraversalEquivalence-\(UUID().uuidString)", isDirectory: true)
        let root = TraversalRootPlanner.normalized(container.path)
        let locked = ["\(root)/locked", "\(root)/d/locked2"]
        defer {
            for path in locked { chmod(path, 0o755) }
            try? FileManager.default.removeItem(atPath: root)
        }
        try buildFixture(root: root)
        for path in locked { chmod(path, 0o000) }
        try await body(root)
    }

    private func buildFixture(root: String) throws {
        let directories = ["a/b", "c", "d/locked2/inner", "e", "locked", "café/深"]
        for directory in directories {
            try FileManager.default.createDirectory(
                atPath: "\(root)/\(directory)", withIntermediateDirectories: true
            )
        }
        let files: [(String, Int)] = [
            ("a/one.bin", 5_000), ("a/b/two.bin", 1), ("a/b/empty", 0),
            ("c/three.bin", 12_288), ("d/four.bin", 4_097), ("d/locked2/inner/hidden.bin", 9_000),
            ("locked/secret.bin", 20_000), ("café/深/日本語.txt", 300), ("top.bin", 70_000),
        ]
        for (path, size) in files {
            try Data(repeating: 0x42, count: size).write(to: URL(fileURLWithPath: "\(root)/\(path)"))
        }
        // 同目录与跨目录硬链接
        try requireZero(link("\(root)/a/one.bin", "\(root)/a/one-link.bin"))
        try requireZero(link("\(root)/a/b/two.bin", "\(root)/c/two-link.bin"))
        try requireZero(link("\(root)/top.bin", "\(root)/café/深/top-link.bin"))
        // 指向目录的符号链接（不跟随）与悬空符号链接
        try requireZero(symlink("../c", "\(root)/a/c-link"))
        try requireZero(symlink("/nonexistent/target", "\(root)/c/dangling"))
        // FIFO：走 fts 的 default 分支
        try requireZero(mkfifo("\(root)/e/pipe", 0o644))
    }

    private func requireZero(_ result: Int32) throws {
        if result != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    // MARK: - 签名

    private func directoryLines(_ snapshot: TraversalSnapshot, root: String) -> [String] {
        snapshot.directories.map { path, measurement in
            "\(relative(path, root: root)) \(measurement.allocatedBytes) "
                + "\(measurement.entryCount) \(measurement.completed)"
        }.sorted()
    }

    private func relative(_ path: String, root: String) -> String {
        if path == root { return "." }
        return path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : "!" + path
    }

    private func lstatIdentity(_ path: String, kind: FileObjectKind) -> FileIdentity? {
        var value = stat()
        guard lstat(path, &value) == 0 else { return nil }
        return FileIdentity(device: UInt64(value.st_dev), inode: UInt64(value.st_ino), kind: kind)
    }
}
