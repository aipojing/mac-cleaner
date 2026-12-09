import Foundation
import MacCleanerCore

/// 卸载确认框使用的数量、大小和推测归属。
struct UninstallSelectionSummary: Equatable {
    let footer: String
    let confirmationMessage: String
    let residualsOnlyMessage: String
    let primaryButtonTitle: String
    let guessedCount: Int
    let residualCount: Int
}

extension AppUninstallerViewModel {
    /// 拖入的 `.app` 不在当前可卸载列表时的提示。支持位置与目录扫描根一致。
    static let unrecognizedApplicationMessage =
        "该应用不在可卸载范围内。支持的位置：/Applications，以及用户主目录下的 Applications。"

    /// 按全选范围预勾，并去掉用户已经手动取消的路径。
    func applyDefaultResidualSelection() {
        guard let residuals else {
            selectedResidualPaths = []
            return
        }
        let defaults = Set(
            residuals.groups.flatMap(\.items)
                .filter(isInSelectAllScope)
                .map(\.path)
        )
        selectedResidualPaths = defaults.subtracting(manuallyClearedResidualPaths)
    }

    /// 后台扫描完成后的勾选：默认范围，加上仍然可选的原勾选，再去掉手动取消的路径。
    func residualSelectionAfterScan(previous: Set<String>) -> Set<String> {
        guard let residuals else { return [] }
        let items = residuals.groups.flatMap(\.items)
        let defaults = Set(items.filter(isInSelectAllScope).map(\.path))
        let selectable = Set(items.filter(\.canSelectIndividually).map(\.path))
        var next = defaults.subtracting(manuallyClearedResidualPaths)
        next.formUnion(previous.intersection(selectable))
        next.subtract(manuallyClearedResidualPaths)
        return next
    }

    func rememberManualSelection(paths: Set<String>, selected: Bool) {
        if selected {
            manuallyClearedResidualPaths.subtract(paths)
        } else {
            manuallyClearedResidualPaths.formUnion(paths)
        }
    }

    var uninstallSelectionSummary: UninstallSelectionSummary {
        let appSize = selectedApp?.bundleSize ?? 0
        let residualSize = selectedResidualSize
        let totalSize = appSize + residualSize
        let selectedItems = residuals?.groups.flatMap(\.items).filter {
            selectedResidualPaths.contains($0.path)
        } ?? []
        let guessedCount = selectedItems.filter {
            $0.ownership == .heuristic || $0.ownership == .unknown
        }.count
        let residualCount = selectedItems.count
        let appText = SizeFormatter.format(bytes: appSize)
        let residualText = SizeFormatter.format(bytes: residualSize)
        let totalText = SizeFormatter.format(bytes: totalSize)
        var confirmation = "将移入废纸篓：应用本体、\(residualCount) 个关联文件，共 \(totalText)"
        var residualsOnly = "将移入废纸篓：\(residualCount) 个关联文件，共 \(residualText)"
        if guessedCount > 0 {
            let guessedLine = "其中 \(guessedCount) 项按名称推测归属"
            confirmation += "\n\(guessedLine)"
            residualsOnly += "\n\(guessedLine)"
        }
        let primary = residualCount == 0
            ? "仅卸载应用"
            : "卸载 \(selectedApp?.name ?? "应用")"
        return UninstallSelectionSummary(
            footer: "应用 \(appText) + 关联文件 \(residualText) = 合计 \(totalText)",
            confirmationMessage: confirmation,
            residualsOnlyMessage: residualsOnly,
            primaryButtonTitle: primary,
            guessedCount: guessedCount,
            residualCount: residualCount
        )
    }
}
