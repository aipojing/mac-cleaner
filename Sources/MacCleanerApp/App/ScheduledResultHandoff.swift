import Foundation
import MacCleanerCore

/// 菜单栏「查看」交给主窗口的后台扫描结果。
@MainActor
@Observable
final class ScheduledResultHandoff {
    var results: [ScanResult]?
    var promptRescan = false
    private(set) var generation = 0

    func present(_ results: [ScanResult]) {
        self.results = results
        promptRescan = false
        generation += 1
    }
}
