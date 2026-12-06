import Foundation
import MacCleanerCore

/// 设置页“扫描目录”：项目构建产物模块的扫描根列表增删。
/// 持久化与校验全部由 Core 的 `ProjectRootStore` 负责。
@Observable
@MainActor
final class ProjectRootsSettingsViewModel {
    private let store: ProjectRootStore
    private(set) var roots: [String] = []
    /// 当前配置中会被扫描忽略的目录（不存在、系统目录等）。
    private(set) var invalidRoots: [ScanIssue] = []
    private(set) var errorMessage: String?

    init(store: ProjectRootStore = ProjectRootStore()) {
        self.store = store
        reload()
    }

    /// 未配置时扫描整个主目录。
    var usesHomeDirectory: Bool { roots.isEmpty }

    func reload() {
        roots = store.load()
        invalidRoots = roots.isEmpty ? [] : store.effectiveRoots().issues
    }

    func add(_ paths: [String]) {
        let additions = paths.filter { !roots.contains($0) }
        guard !additions.isEmpty else { return }
        persist(roots + additions)
    }

    func remove(_ path: String) {
        persist(roots.filter { $0 != path })
    }

    private func persist(_ newRoots: [String]) {
        do {
            try store.save(newRoots)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        reload()
    }
}
