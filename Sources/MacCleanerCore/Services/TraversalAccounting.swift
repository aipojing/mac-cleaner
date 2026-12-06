import Darwin
import Foundation

/// 物理对象键（device + inode）。数值结构体，不再为每个文件拼接 `"dev:ino"` 字符串。
struct LinkedObjectKey: Hashable, Sendable {
    let device: UInt64
    let inode: UInt64
}

/// 硬链接去重账本：同一 device/inode 的物理占用只计一次。
///
/// 只有 `st_nlink > 1` 的对象才可能在一次遍历中出现多次，所以只有这些对象
/// 才查集合；普通文件（绝大多数）直接计入，不做哈希也不占内存。
struct HardLinkLedger {
    private var seenLinkedObjects: Set<LinkedObjectKey> = []

    /// 返回该条目应计入的实际占用（`st_blocks * 512`）；重复的硬链接返回 0。
    mutating func countedBytes(_ value: stat) -> Int64 {
        let bytes = max(0, Int64(value.st_blocks)) * 512
        guard value.st_nlink > 1 else { return bytes }
        let key = LinkedObjectKey(device: UInt64(value.st_dev), inode: UInt64(value.st_ino))
        return seenLinkedObjects.insert(key).inserted ? bytes : 0
    }
}

/// fts 条目的名称（`fts_name`），不经过完整路径。
///
/// `fts_name` 是 C 柔性数组成员，Swift 把它导入成单元素元组；这里按字段偏移
/// 取它的地址，避免依赖 `withUnsafePointer(to:)` 是否给出原地址。
enum FTSEntryName {
    private static let nameOffset = MemoryLayout<FTSENT>.offset(of: \FTSENT.fts_name)!

    /// 根条目（第 0 层）的 `fts_name` 是传给 `fts_open` 的完整路径，这里统一取最后一段。
    static func string(_ entry: UnsafeMutablePointer<FTSENT>) -> String {
        if entry.pointee.fts_level == 0 {
            return (String(cString: entry.pointee.fts_path) as NSString).lastPathComponent
        }
        let pointer = UnsafeRawPointer(entry).advanced(by: nameOffset).assumingMemoryBound(to: CChar.self)
        return String(cString: pointer)
    }
}

/// 一次遍历中同时测量若干后代目录（例如 Rust `target` 下的 `incremental`）。
///
/// 每个后代目录各自做硬链接去重，结果与单独遍历该目录一致；只有目录名命中时
/// 才构造完整路径比较，其余目录零额外分配。
struct SubtreeSizeTracker {
    private struct Frame {
        let level: Int
        let path: String
        var allocatedBytes: Int64 = 0
        var ledger = HardLinkLedger()
    }

    private let paths: Set<String>
    private let names: Set<String>
    private var active: [Frame] = []
    private var finished: [String: Int64] = [:]

    init(paths: Set<String>) {
        self.paths = paths
        self.names = Set(paths.map { ($0 as NSString).lastPathComponent })
    }

    var isEmpty: Bool { paths.isEmpty }

    /// 在 `FTS_D` 时调用。
    mutating func enterDirectory(_ entry: UnsafeMutablePointer<FTSENT>) {
        guard !names.isEmpty, names.contains(FTSEntryName.string(entry)) else { return }
        let path = String(cString: entry.pointee.fts_path)
        guard paths.contains(path) else { return }
        active.append(Frame(level: Int(entry.pointee.fts_level), path: path))
    }

    /// 在 `FTS_DP`（正常结束）或 `FTS_DNR`（无法读取，不会再有 `FTS_DP`）时调用。
    mutating func leaveDirectory(_ entry: UnsafeMutablePointer<FTSENT>) {
        guard let last = active.last, last.level == Int(entry.pointee.fts_level) else { return }
        active.removeLast()
        finished[last.path] = last.allocatedBytes
    }

    /// 在文件与符号链接条目上调用。
    mutating func addObject(_ value: stat) {
        for index in active.indices {
            active[index].allocatedBytes += active[index].ledger.countedBytes(value)
        }
    }

    /// 每个请求的路径都有值；遍历中没遇到的（不存在或不是目录）为 0，
    /// 与单独测量一个不存在的目录结果一致。
    func sizes() -> [String: Int64] {
        var result = finished
        for path in paths where result[path] == nil {
            result[path] = 0
        }
        return result
    }
}
