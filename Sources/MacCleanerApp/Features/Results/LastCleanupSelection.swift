import Foundation
import MacCleanerCore
import os.log

/// 上次实际清理提交的路径。按模块整体替换，损坏文件按没有记录处理。
struct LastCleanupSelection: Equatable, Sendable {
    var pathsByModule: [ModuleIdentifier: Set<String>]

    static func standardize(_ path: String) -> String {
        (path as NSString).standardizingPath
    }

    func contains(_ item: CleanableItem) -> Bool {
        let path = Self.standardize(item.path)
        return pathsByModule[item.category]?.contains(path) == true
    }
}

enum LastSelectionBanner {
    static func text(count: Int) -> String {
        "已按上次清理恢复 \(count) 项勾选"
    }
}

enum LastCleanupSelectionPreference {
    static let storageKey = "rememberLastCleanupSelection"

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: storageKey) != nil else { return true }
        return defaults.bool(forKey: storageKey)
    }

    static func setEnabled(
        _ enabled: Bool,
        in defaults: UserDefaults = .standard,
        store: LastCleanupSelectionStore = LastCleanupSelectionStore()
    ) {
        defaults.set(enabled, forKey: storageKey)
        if !enabled {
            store.deleteFile()
        }
    }
}

struct LastCleanupSelectionStore: Sendable {
    let fileURL: URL
    private static let logger = Logger(subsystem: "com.maccleaner.app", category: "LastSelection")

    init(fileURL: URL = LastCleanupSelectionStore.defaultFileURL) {
        self.fileURL = fileURL
    }

    static var defaultFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base
            .appendingPathComponent("MacCleaner", isDirectory: true)
            .appendingPathComponent("last-selection.json")
    }

    func load() -> LastCleanupSelection? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        guard let decoded = try? JSONDecoder().decode(StoredSelection.self, from: data) else {
            return nil
        }
        var paths: [ModuleIdentifier: Set<String>] = [:]
        for (rawValue, values) in decoded.modules {
            guard let module = ModuleIdentifier(rawValue: rawValue) else { continue }
            paths[module] = Set(values.map(LastCleanupSelection.standardize))
        }
        return LastCleanupSelection(pathsByModule: paths)
    }

    /// 试运行不写入。关闭开关时不写入。本次出现的模块整表替换，其他模块保留。
    func record(
        items: [CleanableItem],
        dryRun: Bool,
        defaults: UserDefaults = .standard
    ) {
        guard !dryRun, LastCleanupSelectionPreference.isEnabled(in: defaults) else { return }
        var selection = load() ?? LastCleanupSelection(pathsByModule: [:])
        let grouped = Dictionary(grouping: items, by: \.category)
        for (module, moduleItems) in grouped {
            selection.pathsByModule[module] = Set(
                moduleItems.map { LastCleanupSelection.standardize($0.path) }
            )
        }
        do {
            try write(selection)
        } catch {
            Self.logger.error("未能写入上次清理勾选: \(error.localizedDescription, privacy: .public)")
        }
    }

    func deleteFile() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            try FileManager.default.removeItem(at: fileURL)
        } catch {
            Self.logger.error("未能删除上次清理勾选: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func write(_ selection: LastCleanupSelection) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var modules: [String: [String]] = [:]
        for (module, paths) in selection.pathsByModule {
            modules[module.rawValue] = paths.sorted()
        }
        let data = try JSONEncoder().encode(StoredSelection(modules: modules))
        try data.write(to: fileURL, options: .atomic)
    }
}

private struct StoredSelection: Codable {
    var modules: [String: [String]]
}
