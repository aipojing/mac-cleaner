import Foundation

extension ApplicationScanSnapshot {
    /// 卸载成功后由卸载前的扫描结果派生出新的展示快照，不访问文件系统。
    ///
    /// - 应用已移除：从目录与关联结果中去掉该应用。
    /// - 只删了残留：保留应用，去掉本次提交且未出现在失败列表中的条目。
    /// - 其他应用的数据原样保留。派生结果只用于先行展示，后台重扫会纠正偏差。
    public func applyingUninstall(
        of appKey: ApplicationCatalogKey,
        report: UninstallReport,
        submittedResidualPaths: Set<String>
    ) -> ApplicationScanSnapshot {
        if report.appRemoved {
            return replacing(
                applications: catalog.applications.filter { $0.catalogKey != appKey },
                residualsByKey: residuals.residualsByApplicationKey.filter { $0.key != appKey }
            )
        }
        guard report.residualsRemoved > 0 else { return self }

        let failedPaths = Set(report.residualFailures.map(\.path))
        let removedPaths = submittedResidualPaths.subtracting(failedPaths)
        var residualsByKey = residuals.residualsByApplicationKey
        if let current = residualsByKey[appKey] {
            residualsByKey[appKey] = Self.removing(removedPaths, from: current)
        }
        return replacing(applications: catalog.applications, residualsByKey: residualsByKey)
    }

    private static func removing(_ paths: Set<String>, from files: AppResidualFiles) -> AppResidualFiles {
        AppResidualFiles(groups: files.groups.map { group in
            ResidualGroup(
                id: group.id,
                label: group.label,
                items: group.items.filter { !paths.contains($0.path) }
            )
        })
    }

    private func replacing(
        applications: [InstalledApp],
        residualsByKey: [ApplicationCatalogKey: AppResidualFiles]
    ) -> ApplicationScanSnapshot {
        let newCatalog = InstalledApplicationCatalog(
            applications: applications,
            diagnostics: catalog.diagnostics
        )
        let newResiduals = ResidualDiscoverySnapshot(
            residualsByApplicationKey: residualsByKey,
            rootSignatures: residuals.rootSignatures,
            vendorSignatures: residuals.vendorSignatures,
            catalogGeneration: newCatalog.generation,
            scannedAt: residuals.scannedAt,
            enumerationMetrics: residuals.enumerationMetrics,
            candidateFacts: residuals.candidateFacts,
            diagnostics: residuals.diagnostics
        )
        return ApplicationScanSnapshot(
            catalog: newCatalog,
            residuals: newResiduals,
            startedAt: startedAt,
            completedAt: completedAt
        )
    }
}
