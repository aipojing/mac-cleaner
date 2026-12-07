import Darwin
import Foundation
import MacCleanerCore

// MARK: - Synthetic tree suite (M4 遍历性能)
//
// 用法：
//   MacCleanerBenchmarks --suite synthetic-tree create <root>
//   MacCleanerBenchmarks --suite synthetic-tree snapshot <root> [并发度]
//   MacCleanerBenchmarks --suite synthetic-tree fallback <root>
//   MacCleanerBenchmarks --suite synthetic-tree du <root>
//   MacCleanerBenchmarks --suite synthetic-tree remove <root>
//   MacCleanerBenchmarks --suite synthetic-tree dev-cache-roots
//
// 合成树：10 个顶层目录 × 100 个中间目录 × 50 个叶目录，每个叶目录 10 个文件，
// 共 50 万个文件条目、约 5.1 万个目录；其中 1 万个文件条目是指向另一个叶目录
// 文件的硬链接。偶数编号文件写 1 字节（占 1 个块），奇数编号为空文件，
// 整棵树约 1 GB 实际占用。
//
// 每次测量在独立进程里运行，峰值常驻内存取 `ru_maxrss`（进程生命周期峰值）。

private enum SyntheticTreeLayout {
    static let topCount = 10
    static let middleCount = 100
    static let leafCount = 50
    static let filesPerLeaf = 10
    /// 每 5 个叶目录中的第二个，把最后一个文件替换成指向上一个叶目录 f0 的硬链接：共 1 万个。
    static let hardLinkStride = 5

    static var leafDirectoryCount: Int { topCount * middleCount * leafCount }
    static var fileEntryCount: Int { leafDirectoryCount * filesPerLeaf }
    static var hardLinkCount: Int { leafDirectoryCount / hardLinkStride }

    static func topPath(_ root: String, _ top: Int) -> String { "\(root)/t\(top)" }
    static func middlePath(_ root: String, _ top: Int, _ middle: Int) -> String {
        "\(topPath(root, top))/m\(middle)"
    }
    static func leafPath(_ root: String, _ top: Int, _ middle: Int, _ leaf: Int) -> String {
        "\(middlePath(root, top, middle))/l\(leaf)"
    }
}

enum SyntheticTreeBenchmarkError: Error, CustomStringConvertible {
    case usage
    case posix(String, Int32)

    var description: String {
        switch self {
        case .usage:
            return "用法: --suite synthetic-tree create|snapshot|fallback|du|remove <root> [并发度]"
                + " | dev-cache-roots"
        case .posix(let operation, let code):
            return "\(operation) 失败: \(String(cString: strerror(code)))"
        }
    }
}

private struct ResourceSample {
    let wallNanoseconds: UInt64
    let userMicroseconds: Int64
    let systemMicroseconds: Int64
    let peakResidentBytes: Int64

    static func now(who: Int32 = RUSAGE_SELF) -> Self {
        var usage = rusage()
        getrusage(who, &usage)
        return Self(
            wallNanoseconds: DispatchTime.now().uptimeNanoseconds,
            userMicroseconds: Int64(usage.ru_utime.tv_sec) * 1_000_000 + Int64(usage.ru_utime.tv_usec),
            systemMicroseconds: Int64(usage.ru_stime.tv_sec) * 1_000_000 + Int64(usage.ru_stime.tv_usec),
            // macOS 的 ru_maxrss 单位是字节
            peakResidentBytes: Int64(usage.ru_maxrss)
        )
    }
}

private struct ResourceDelta {
    let start: ResourceSample
    let end: ResourceSample

    var json: String {
        let wall = Double(end.wallNanoseconds - start.wallNanoseconds) / 1_000_000
        let user = Double(end.userMicroseconds - start.userMicroseconds) / 1_000
        let system = Double(end.systemMicroseconds - start.systemMicroseconds) / 1_000
        return "\"wall_ms\":\(syntheticFormat(wall)),\"user_ms\":\(syntheticFormat(user)),\"sys_ms\":\(syntheticFormat(system)),"
            + "\"peak_rss_mb\":\(syntheticFormat(Double(end.peakResidentBytes) / 1_048_576)),"
            + "\"rss_before_mb\":\(syntheticFormat(Double(start.peakResidentBytes) / 1_048_576))"
    }
}

func runSyntheticTreeBenchmark(arguments: [String]) async -> Int32 {
    do {
        guard let mode = arguments.first else { throw SyntheticTreeBenchmarkError.usage }
        if mode == "dev-cache-roots" {
            printDeveloperCacheRoots()
            return 0
        }
        guard arguments.count >= 2 else { throw SyntheticTreeBenchmarkError.usage }
        let root = arguments[1]
        switch mode {
        case "create":
            try createSyntheticTree(at: root)
        case "snapshot":
            let concurrency = arguments.count >= 3 ? Int(arguments[2]) : nil
            try await measureSnapshot(root: root, concurrency: concurrency)
        case "fallback":
            await measureFallback(root: root)
        case "du":
            try measureDu(root: root)
        case "remove":
            try FileManager.default.removeItem(atPath: root)
            print("{\"suite\":\"synthetic-tree\",\"mode\":\"remove\",\"root\":\"\(root)\"}")
        default:
            throw SyntheticTreeBenchmarkError.usage
        }
        return 0
    } catch {
        fputs("synthetic-tree benchmark 失败: \(error)\n", stderr)
        return 1
    }
}

// MARK: - 创建

private func createSyntheticTree(at root: String) throws {
    let started = ResourceSample.now()
    try makeDirectory(root)
    var regularFiles = 0
    var hardLinks = 0
    var previousLeafFirstFile: String?
    var leafIndex = 0
    for top in 0..<SyntheticTreeLayout.topCount {
        try makeDirectory(SyntheticTreeLayout.topPath(root, top))
        for middle in 0..<SyntheticTreeLayout.middleCount {
            try makeDirectory(SyntheticTreeLayout.middlePath(root, top, middle))
            for leaf in 0..<SyntheticTreeLayout.leafCount {
                let leafPath = SyntheticTreeLayout.leafPath(root, top, middle, leaf)
                try makeDirectory(leafPath)
                let linkTarget = leafIndex % SyntheticTreeLayout.hardLinkStride == 1
                    ? previousLeafFirstFile
                    : nil
                let counts = try populateLeaf(leafPath, hardLinkTarget: linkTarget)
                regularFiles += counts.regular
                hardLinks += counts.hardLinks
                previousLeafFirstFile = "\(leafPath)/f0"
                leafIndex += 1
            }
        }
    }
    let delta = ResourceDelta(start: started, end: .now())
    print(
        "{\"suite\":\"synthetic-tree\",\"mode\":\"create\",\"root\":\"\(root)\","
            + "\"regular_files\":\(regularFiles),\"hard_links\":\(hardLinks),"
            + "\"leaf_directories\":\(leafIndex),\(delta.json)}"
    )
}

private func populateLeaf(_ leafPath: String, hardLinkTarget: String?) throws -> (regular: Int, hardLinks: Int) {
    var regular = 0
    var hardLinks = 0
    let payload: [UInt8] = [0x5A]
    for index in 0..<SyntheticTreeLayout.filesPerLeaf {
        let filePath = "\(leafPath)/f\(index)"
        if index == SyntheticTreeLayout.filesPerLeaf - 1, let hardLinkTarget {
            guard link(hardLinkTarget, filePath) == 0 else {
                throw SyntheticTreeBenchmarkError.posix("link \(filePath)", errno)
            }
            hardLinks += 1
            continue
        }
        let descriptor = open(filePath, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
        guard descriptor >= 0 else { throw SyntheticTreeBenchmarkError.posix("open \(filePath)", errno) }
        defer { close(descriptor) }
        if index % 2 == 0 {
            guard write(descriptor, payload, payload.count) == payload.count else {
                throw SyntheticTreeBenchmarkError.posix("write \(filePath)", errno)
            }
        }
        regular += 1
    }
    return (regular, hardLinks)
}

private func makeDirectory(_ path: String) throws {
    guard mkdir(path, 0o755) == 0 || errno == EEXIST else {
        throw SyntheticTreeBenchmarkError.posix("mkdir \(path)", errno)
    }
}

// MARK: - 测量

/// 快照构建：不给并发度时对整棵树建一个快照（单个遍历任务）；
/// 给出并发度时，用该并发度的执行器对 10 个顶层目录各建一个快照。
private func measureSnapshot(root: String, concurrency: Int?) async throws {
    let started = ResourceSample.now()
    let summary: (directories: Int, visited: Int, allocated: Int64, entries: Int)
    if let concurrency {
        let tops = (0..<SyntheticTreeLayout.topCount).map { SyntheticTreeLayout.topPath(root, $0) }
        let executor = FileTraversalExecutor(maxConcurrentJobs: concurrency)
        let store = TraversalSnapshotStore(roots: tops, executor: executor)
        summary = try await withThrowingTaskGroup(of: DirectorySizeMeasurement?.self) { group in
            for top in tops {
                group.addTask { try await store.measurement(at: top) }
            }
            var allocated: Int64 = 0
            var entries = 0
            for try await measurement in group {
                allocated += measurement?.allocatedBytes ?? 0
                entries += measurement?.entryCount ?? 0
            }
            return (0, 0, allocated, entries)
        }
    } else {
        let executor = FileTraversalExecutor(maxConcurrentJobs: 1)
        let snapshot = try await TraversalSnapshotBuilder(executor: executor).build(root: root)
        let measurement = snapshot.measurement(at: root)
        summary = (
            snapshot.directories.count,
            snapshot.visitedEntryCount,
            measurement?.allocatedBytes ?? 0,
            measurement?.entryCount ?? 0
        )
        withExtendedLifetime(snapshot) {}
    }
    let delta = ResourceDelta(start: started, end: .now())
    print(
        "{\"suite\":\"synthetic-tree\",\"mode\":\"snapshot\","
            + "\"concurrency\":\(concurrency.map(String.init) ?? "null"),"
            + "\"directories\":\(summary.directories),\"visited\":\(summary.visited),"
            + "\"allocated_bytes\":\(summary.allocated),\"entry_count\":\(summary.entries),\(delta.json)}"
    )
}

/// 回退测量路径（`DiskScanner.directorySizeAsync`）对整棵树的耗时。
private func measureFallback(root: String) async {
    let started = ResourceSample.now()
    let scanner = DiskScanner(executor: FileTraversalExecutor(maxConcurrentJobs: 1))
    let size = await scanner.directorySizeAsync(at: root)
    let delta = ResourceDelta(start: started, end: .now())
    print(
        "{\"suite\":\"synthetic-tree\",\"mode\":\"fallback\",\"allocated_bytes\":\(size),\(delta.json)}"
    )
}

/// 对照：同一棵树上 `du -sk` 的墙钟与子进程 CPU。
private func measureDu(root: String) throws {
    let started = ResourceSample.now(who: RUSAGE_CHILDREN)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/du")
    process.arguments = ["-sk", root]
    let pipe = Pipe()
    process.standardOutput = pipe
    try process.run()
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let delta = ResourceDelta(start: started, end: .now(who: RUSAGE_CHILDREN))
    let kilobytes = String(decoding: output, as: UTF8.self).split(separator: "\t").first.map(String.init) ?? "0"
    print(
        "{\"suite\":\"synthetic-tree\",\"mode\":\"du\",\"kilobytes\":\(kilobytes),"
            + "\"exit\":\(process.terminationStatus),\(delta.json)}"
    )
}

/// 打印开发者缓存模块在本机实际会遍历的快照根（存在的最外层目录），
/// 供 `du -sk` 对照使用。
private func printDeveloperCacheRoots() {
    let roots = TraversalRootPlanner.minimalRoots(DeveloperCachesModule().directorySizeRoots)
    let scanner = DiskScanner()
    for root in roots where scanner.directoryExists(at: root) {
        print(root)
    }
}

private func syntheticFormat(_ value: Double) -> String {
    String(format: "%.1f", value)
}
