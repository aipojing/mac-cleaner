import Foundation
import MacCleanerCore

/// 活动监视器排序键。
enum ProcessSortKey: String, CaseIterable, Sendable {
    case memory = "内存"
    case cpu    = "CPU"
    case name   = "名称"
}

/// 进程分组键：稳定 id + 显示名。
struct ProcessGroupKey: Hashable, Sendable {
    let id: String
    let displayName: String
}

/// 同一应用（或同一可执行文件）的进程聚合。不可变值类型。
struct ProcessGroup: Identifiable, Sendable {
    /// 分组键（最外层 .app 路径 / 可执行文件路径 / `name:` + 进程名）。
    let id: String
    let displayName: String
    let processes: [RunningProcess]
    let totalCPUPercent: Double
    let totalMemoryBytes: UInt64

    var isSingleProcess: Bool { processes.count == 1 }
}

/// 进程按应用聚合的纯函数集合。
enum ProcessGrouping {
    private static let bundleSuffix = ".app"
    private static let nameKeyPrefix = "name:"

    /// 分组键：路径位于 .app 内取最外层 bundle；否则按完整可执行路径；
    /// 路径为空时按进程名。
    static func key(for process: RunningProcess) -> ProcessGroupKey {
        guard !process.path.isEmpty else {
            return ProcessGroupKey(id: nameKeyPrefix + process.name, displayName: process.name)
        }
        if let bundle = outermostBundle(in: process.path) {
            return bundle
        }
        return ProcessGroupKey(id: process.path, displayName: process.name)
    }

    /// 聚合并排序：分组按合计值排序，组内进程按同一键排序。
    static func groups(
        from processes: [RunningProcess],
        sortKey: ProcessSortKey,
        ascending: Bool
    ) -> [ProcessGroup] {
        var order: [ProcessGroupKey] = []
        var buckets: [ProcessGroupKey: [RunningProcess]] = [:]
        for process in processes {
            let key = key(for: process)
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(process)
        }
        let groups = order.map { key in
            makeGroup(key: key, members: sorted(buckets[key] ?? [], by: sortKey, ascending: ascending))
        }
        return sorted(groups, by: sortKey, ascending: ascending)
    }

    /// 进程排序（供平铺列表与组内排序共用）。
    static func sorted(
        _ processes: [RunningProcess],
        by sortKey: ProcessSortKey,
        ascending: Bool
    ) -> [RunningProcess] {
        processes.sorted { a, b in
            let primary = compare(
                sortKey,
                memory: (a.residentMemoryBytes, b.residentMemoryBytes),
                cpu: (a.cpuPercent, b.cpuPercent),
                name: (a.name, b.name)
            )
            if let primary { return ascending ? !primary : primary }
            return a.id < b.id
        }
    }

    // MARK: - Private

    private static func sorted(
        _ groups: [ProcessGroup],
        by sortKey: ProcessSortKey,
        ascending: Bool
    ) -> [ProcessGroup] {
        groups.sorted { a, b in
            let primary = compare(
                sortKey,
                memory: (a.totalMemoryBytes, b.totalMemoryBytes),
                cpu: (a.totalCPUPercent, b.totalCPUPercent),
                name: (a.displayName, b.displayName)
            )
            if let primary { return ascending ? !primary : primary }
            return a.id < b.id
        }
    }

    /// 默认方向：内存/CPU 从大到小，名称 A→Z；相等返回 nil 交给稳定的次级键。
    private static func compare(
        _ sortKey: ProcessSortKey,
        memory: (UInt64, UInt64),
        cpu: (Double, Double),
        name: (String, String)
    ) -> Bool? {
        switch sortKey {
        case .memory:
            return memory.0 == memory.1 ? nil : memory.0 > memory.1
        case .cpu:
            return cpu.0 == cpu.1 ? nil : cpu.0 > cpu.1
        case .name:
            let result = name.0.localizedCompare(name.1)
            return result == .orderedSame ? nil : result == .orderedAscending
        }
    }

    private static func makeGroup(key: ProcessGroupKey, members: [RunningProcess]) -> ProcessGroup {
        ProcessGroup(
            id: key.id,
            displayName: key.displayName,
            processes: members,
            totalCPUPercent: members.reduce(0) { $0 + $1.cpuPercent },
            totalMemoryBytes: members.reduce(0) { $0 + $1.residentMemoryBytes }
        )
    }

    /// 只把目录片段（非最后一段）视作 bundle，取第一个即最外层。
    private static func outermostBundle(in path: String) -> ProcessGroupKey? {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count > 1 else { return nil }
        for index in 0..<(components.count - 1) {
            let component = components[index]
            guard component.count > bundleSuffix.count,
                  component.lowercased().hasSuffix(bundleSuffix) else { continue }
            let bundlePath = components[0...index].joined(separator: "/")
            let name = String(component.dropLast(bundleSuffix.count))
            return ProcessGroupKey(id: bundlePath, displayName: name)
        }
        return nil
    }
}
