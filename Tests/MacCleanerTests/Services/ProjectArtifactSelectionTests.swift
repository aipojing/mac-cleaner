import Foundation
import Testing
@testable import MacCleanerCore

/// 命令行清理筛选（A1.12、A1.20 的 Core 部分）。
@Suite("Project artifact selection")
struct ProjectArtifactSelectionTests {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    private func item(
        _ path: String,
        daysAgo: Double?,
        ecosystem: String = "node",
        tags: [String] = []
    ) -> CleanableItem {
        CleanableItem(
            path: path,
            displayName: path,
            size: 1,
            category: .projectArtifacts,
            subcategory: ecosystem,
            evidenceTags: ["build-artifact", ecosystem] + tags,
            lastActivityDate: daysAgo.map { now.addingTimeInterval(-$0 * 86_400) }
        )
    }

    @Test("A1.12 默认 7 天：只纳入 10 天前的项目")
    func defaultStaleDays() {
        let items = [item("/a/node_modules", daysAgo: 3), item("/b/node_modules", daysAgo: 10)]
        let selected = ProjectArtifactSelection.select(items, staleDays: 7, incrementalOnly: false, now: now)
        #expect(selected.map(\.path) == ["/b/node_modules"])
        #expect(ProjectArtifactSelection.defaultStaleDays == 7)
    }

    @Test("A1.12 --stale-days 0 全部纳入；30 全部排除")
    func staleDaysOverrides() {
        let items = [item("/a/node_modules", daysAgo: 3), item("/b/node_modules", daysAgo: 10)]
        #expect(ProjectArtifactSelection.select(items, staleDays: 0, incrementalOnly: false, now: now).count == 2)
        #expect(ProjectArtifactSelection.select(items, staleDays: 30, incrementalOnly: false, now: now).isEmpty)
    }

    @Test("lastActivityDate 为 nil 的条目不纳入（含 --stale-days 0）")
    func nilActivityExcluded() {
        let items = [item("/a/node_modules", daysAgo: nil)]
        #expect(ProjectArtifactSelection.select(items, staleDays: 0, incrementalOnly: false, now: now).isEmpty)
    }

    @Test("A1.20 --incremental-only：Rust 只纳入 incremental，Node 照常")
    func incrementalOnly() {
        let items = [
            item("/r/target", daysAgo: 20, ecosystem: "cargo"),
            item("/r/target/debug/incremental", daysAgo: 20, ecosystem: "cargo",
                 tags: ["cargo-incremental", "sub-artifact"]),
            item("/n/node_modules", daysAgo: 20),
        ]
        let selected = ProjectArtifactSelection.select(items, staleDays: 0, incrementalOnly: true, now: now)
        #expect(selected.map(\.path) == ["/r/target/debug/incremental", "/n/node_modules"])
    }

    @Test("不加 --incremental-only 时纳入整个 target，子条目按覆盖规则去掉")
    func wholeTargetByDefault() {
        let items = [
            item("/r/target", daysAgo: 20, ecosystem: "cargo"),
            item("/r/target/debug/incremental", daysAgo: 20, ecosystem: "cargo",
                 tags: ["cargo-incremental", "sub-artifact"]),
        ]
        let selected = ProjectArtifactSelection.select(items, staleDays: 0, incrementalOnly: false, now: now)
        #expect(selected.map(\.path) == ["/r/target"])
    }

    @Test("其它模块条目原样通过")
    func otherModulesUntouched() {
        let other = CleanableItem(path: "/x", displayName: "x", size: 1, category: .systemLogs)
        let selected = ProjectArtifactSelection.select([other], staleDays: 7, incrementalOnly: true, now: now)
        #expect(selected.map(\.id) == [other.id])
    }
}
