import Darwin
import Foundation

public struct ApplicationAssociationRuleStore: Sendable {
    private struct LocatedPathRule: Sendable {
        let rule: ApplicationAssociationPathRule
        let location: String
    }

    private struct ParsedApplication {
        let bundleIdentifier: String
        let aliases: [String]
        let paths: [LocatedPathRule]
    }

    private struct AccumulatedApplication {
        var aliases: [String]
        var paths: [LocatedPathRule]
    }

    private struct PathSignature: Hashable {
        let root: ApplicationAssociationRoot
        let template: String
    }

    private struct LocatedResolvedPath: Sendable {
        let path: ResolvedApplicationAssociationPath
        let canonicalPath: String
        let location: String
    }

    private struct FinalPathSignature: Hashable {
        let applicationKey: ApplicationCatalogKey
        let canonicalPath: String
    }

    private static let documentFields: Set<String> = ["version", "applications"]
    private static let applicationFields: Set<String> = ["bundleIdentifier", "aliases", "paths"]
    private static let pathFields: Set<String> = ["root", "template", "ownership"]
    private static let templateVariables = ["bundleID", "appName", "vendor", "product"]
    private static let wildcardCharacters = CharacterSet(charactersIn: "*?[]{}")

    public let applications: [ApplicationAssociationApplicationRule]
    public let diagnostics: [ApplicationAssociationRuleDiagnostic]
    private let rulesByBundleIdentifier: [String: [LocatedPathRule]]
    private let rootURLs: [ApplicationAssociationRoot: URL]

    public init(homeDirectory: String = NSHomeDirectory()) {
        self.init(rootURLs: Self.defaultRootURLs(homeDirectory: homeDirectory))
    }

    public static func defaultRootURLs(
        homeDirectory: String = NSHomeDirectory()
    ) -> [ApplicationAssociationRoot: URL] {
        let home = URL(fileURLWithPath: homeDirectory, isDirectory: true).standardizedFileURL
        let library = home.appendingPathComponent("Library", isDirectory: true)
        return [
            .applicationSupport: library.appendingPathComponent("Application Support", isDirectory: true),
            .caches: library.appendingPathComponent("Caches", isDirectory: true),
            .logs: library.appendingPathComponent("Logs", isDirectory: true),
            .preferences: library.appendingPathComponent("Preferences", isDirectory: true),
            .launchAgents: library.appendingPathComponent("LaunchAgents", isDirectory: true),
            .launchDaemons: URL(fileURLWithPath: "/Library/LaunchDaemons", isDirectory: true),
            .savedApplicationState: library.appendingPathComponent("Saved Application State", isDirectory: true),
            .containers: library.appendingPathComponent("Containers", isDirectory: true),
            .groupContainers: library.appendingPathComponent("Group Containers", isDirectory: true),
            .applicationScripts: library.appendingPathComponent("Application Scripts", isDirectory: true),
            .httpStorages: library.appendingPathComponent("HTTPStorages", isDirectory: true),
            .webKit: library.appendingPathComponent("WebKit", isDirectory: true),
            .userDiagnosticReports: library
                .appendingPathComponent("Logs", isDirectory: true)
                .appendingPathComponent("DiagnosticReports", isDirectory: true),
            .systemDiagnosticReports: URL(
                fileURLWithPath: "/Library/Logs/DiagnosticReports",
                isDirectory: true
            ),
        ]
    }

    public init(rootURLs: [ApplicationAssociationRoot: URL]) {
        guard let url = Bundle.module.url(
            forResource: "ApplicationAssociationRules",
            withExtension: "json"
        ), let data = try? Data(contentsOf: url) else {
            self.init(data: Data(), rootURLs: rootURLs)
            return
        }
        self.init(data: data, rootURLs: rootURLs)
    }

    public init(
        data: Data,
        rootURLs: [ApplicationAssociationRoot: URL]
    ) {
        self.rootURLs = rootURLs

        var collectedDiagnostics: [ApplicationAssociationRuleDiagnostic] = []
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let document = object as? [String: Any]
        else {
            self.applications = []
            self.rulesByBundleIdentifier = [:]
            self.diagnostics = [Self.diagnostic(
                location: "$",
                reason: .invalidDocument,
                scope: .document,
                detail: "顶层必须是可解析的 JSON object"
            )]
            return
        }

        let unknownDocumentFields = Set(document.keys).subtracting(Self.documentFields).sorted()
        if !unknownDocumentFields.isEmpty {
            self.applications = []
            self.rulesByBundleIdentifier = [:]
            self.diagnostics = unknownDocumentFields.map {
                Self.diagnostic(
                    location: "$.\($0)",
                    reason: .unknownField,
                    scope: .document,
                    detail: "未知顶层字段"
                )
            }
            return
        }

        guard let version = Self.integer(document["version"]) else {
            self.applications = []
            self.rulesByBundleIdentifier = [:]
            self.diagnostics = [Self.diagnostic(
                location: "$.version",
                reason: .invalidDocument,
                scope: .document,
                detail: "version 必须是整数"
            )]
            return
        }
        guard version == 1 else {
            self.applications = []
            self.rulesByBundleIdentifier = [:]
            self.diagnostics = [Self.diagnostic(
                location: "$.version",
                reason: .unsupportedVersion,
                scope: .document,
                detail: "只支持 schema version 1"
            )]
            return
        }
        guard let rawApplications = document["applications"] as? [Any] else {
            self.applications = []
            self.rulesByBundleIdentifier = [:]
            self.diagnostics = [Self.diagnostic(
                location: "$.applications",
                reason: .invalidDocument,
                scope: .document,
                detail: "applications 必须是数组"
            )]
            return
        }

        var parsedApplications: [ParsedApplication] = []
        for (index, rawApplication) in rawApplications.enumerated() {
            let location = "$.applications[\(index)]"
            if let parsed = Self.parseApplication(
                rawApplication,
                location: location,
                diagnostics: &collectedDiagnostics
            ) {
                parsedApplications.append(parsed)
            }
        }

        var bundleOrder: [String] = []
        var accumulated: [String: AccumulatedApplication] = [:]
        for application in parsedApplications {
            if accumulated[application.bundleIdentifier] == nil {
                bundleOrder.append(application.bundleIdentifier)
                accumulated[application.bundleIdentifier] = AccumulatedApplication(
                    aliases: [],
                    paths: []
                )
            }
            accumulated[application.bundleIdentifier]?.aliases.append(contentsOf: application.aliases)
            accumulated[application.bundleIdentifier]?.paths.append(contentsOf: application.paths)
        }

        var publicApplications: [ApplicationAssociationApplicationRule] = []
        var locatedRules: [String: [LocatedPathRule]] = [:]
        for bundleIdentifier in bundleOrder {
            guard let application = accumulated[bundleIdentifier] else { continue }
            let acceptedPaths = Self.removeDuplicateAndConflictingPaths(
                application.paths,
                diagnostics: &collectedDiagnostics
            )
            publicApplications.append(ApplicationAssociationApplicationRule(
                bundleIdentifier: bundleIdentifier,
                aliases: Self.stableUnique(application.aliases),
                paths: acceptedPaths.map(\.rule)
            ))
            locatedRules[bundleIdentifier] = acceptedPaths
        }

        self.applications = publicApplications
        self.rulesByBundleIdentifier = locatedRules
        self.diagnostics = collectedDiagnostics
    }

    public func resolve(for application: InstalledApp) -> ApplicationAssociationResolution {
        let locatedRules = rulesByBundleIdentifier[application.bundleID] ?? []
        var candidates: [LocatedResolvedPath] = []
        var resolutionDiagnostics: [ApplicationAssociationRuleDiagnostic] = []

        for locatedRule in locatedRules {
            let pathRule = locatedRule.rule
            guard let rootURL = rootURLs[pathRule.root] else {
                resolutionDiagnostics.append(Self.diagnostic(
                    location: locatedRule.location,
                    reason: .missingRoot,
                    scope: .expansion,
                    detail: "未配置根目录 \(pathRule.root.rawValue)"
                ))
                continue
            }

            let substitutions: [String: String?] = [
                "bundleID": application.bundleID,
                "appName": application.name,
                "vendor": application.vendorToken,
                "product": application.productToken,
            ]
            var expanded = pathRule.template
            var unsafeVariable: String?
            for variable in Self.templateVariables {
                let placeholder = "${\(variable)}"
                guard expanded.contains(placeholder) else { continue }
                guard let value = substitutions[variable] ?? nil,
                      Self.isSafeVariableValue(value)
                else {
                    unsafeVariable = variable
                    break
                }
                expanded = expanded.replacingOccurrences(of: placeholder, with: value)
            }
            if let unsafeVariable {
                resolutionDiagnostics.append(Self.diagnostic(
                    location: locatedRule.location + ".template",
                    reason: .unsafeExpansion,
                    scope: .expansion,
                    detail: "变量 \(unsafeVariable) 缺失或包含不安全路径内容"
                ))
                continue
            }

            guard let canonicalRoot = Self.safelyResolvingPath(rootURL),
                  let candidate = Self.safelyResolvingPath(canonicalRoot
                    .appendingPathComponent(expanded, isDirectory: false)
                    .standardized)
            else {
                resolutionDiagnostics.append(Self.diagnostic(
                    location: locatedRule.location + ".template",
                    reason: .unsafeExpansion,
                    scope: .expansion,
                    detail: "路径包含无法安全解析的符号链接"
                ))
                continue
            }
            guard Self.isDescendant(candidate.path, of: canonicalRoot.path) else {
                resolutionDiagnostics.append(Self.diagnostic(
                    location: locatedRule.location + ".template",
                    reason: .unsafeExpansion,
                    scope: .expansion,
                    detail: "展开路径越过配置根目录"
                ))
                continue
            }

            candidates.append(LocatedResolvedPath(
                path: ResolvedApplicationAssociationPath(
                    applicationKey: application.catalogKey,
                    path: Self.presentedPath(
                        candidate,
                        canonicalRoot: canonicalRoot,
                        configuredRoot: rootURL
                    ).path,
                    ownership: pathRule.ownership,
                    root: pathRule.root
                ),
                canonicalPath: candidate.path,
                location: locatedRule.location
            ))
        }

        let paths = Self.removeDuplicateAndConflictingResolvedPaths(
            candidates,
            diagnostics: &resolutionDiagnostics
        )

        return ApplicationAssociationResolution(
            paths: paths.sorted { lhs, rhs in
                if lhs.path != rhs.path { return lhs.path < rhs.path }
                return lhs.root.rawValue < rhs.root.rawValue
            },
            diagnostics: resolutionDiagnostics
        )
    }

    private static func removeDuplicateAndConflictingResolvedPaths(
        _ paths: [LocatedResolvedPath],
        diagnostics: inout [ApplicationAssociationRuleDiagnostic]
    ) -> [ResolvedApplicationAssociationPath] {
        var order: [FinalPathSignature] = []
        var grouped: [FinalPathSignature: [LocatedResolvedPath]] = [:]
        for path in paths {
            let signature = FinalPathSignature(
                applicationKey: path.path.applicationKey,
                canonicalPath: path.canonicalPath
            )
            if grouped[signature] == nil { order.append(signature) }
            grouped[signature, default: []].append(path)
        }

        var accepted: [ResolvedApplicationAssociationPath] = []
        for signature in order {
            guard let group = grouped[signature], let first = group.first else { continue }
            let ownerships = Set(group.map(\.path.ownership))
            guard ownerships.count == 1 else {
                diagnostics.append(diagnostic(
                    location: first.location,
                    reason: .conflictingRule,
                    scope: .expansion,
                    detail: "同一应用的最终路径声明了冲突 ownership：\(signature.canonicalPath)"
                ))
                continue
            }
            accepted.append(first.path)
        }
        return accepted
    }

    private static func parseApplication(
        _ value: Any,
        location: String,
        diagnostics: inout [ApplicationAssociationRuleDiagnostic]
    ) -> ParsedApplication? {
        guard let object = value as? [String: Any] else {
            diagnostics.append(diagnostic(
                location: location,
                reason: .invalidApplication,
                scope: .application,
                detail: "application 必须是 object"
            ))
            return nil
        }

        let unknownFields = Set(object.keys).subtracting(applicationFields).sorted()
        if !unknownFields.isEmpty {
            diagnostics.append(contentsOf: unknownFields.map {
                diagnostic(
                    location: location + "." + $0,
                    reason: .unknownField,
                    scope: .application,
                    detail: "未知 application 字段"
                )
            })
            return nil
        }

        guard let bundleIdentifier = object["bundleIdentifier"] as? String,
              !bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            diagnostics.append(diagnostic(
                location: location + ".bundleIdentifier",
                reason: .invalidApplication,
                scope: .application,
                detail: "bundleIdentifier 必须是非空字符串"
            ))
            return nil
        }
        guard let rawAliases = object["aliases"] as? [Any],
              rawAliases.allSatisfy({ $0 is String })
        else {
            diagnostics.append(diagnostic(
                location: location + ".aliases",
                reason: .invalidApplication,
                scope: .application,
                detail: "aliases 必须是字符串数组"
            ))
            return nil
        }
        guard let rawPaths = object["paths"] as? [Any] else {
            diagnostics.append(diagnostic(
                location: location + ".paths",
                reason: .invalidApplication,
                scope: .application,
                detail: "paths 必须是数组"
            ))
            return nil
        }

        var parsedPaths: [LocatedPathRule] = []
        for (index, rawPath) in rawPaths.enumerated() {
            let pathLocation = location + ".paths[\(index)]"
            if let path = parsePath(
                rawPath,
                location: pathLocation,
                diagnostics: &diagnostics
            ) {
                parsedPaths.append(path)
            }
        }

        return ParsedApplication(
            bundleIdentifier: bundleIdentifier,
            aliases: rawAliases.compactMap { $0 as? String },
            paths: parsedPaths
        )
    }

    private static func parsePath(
        _ value: Any,
        location: String,
        diagnostics: inout [ApplicationAssociationRuleDiagnostic]
    ) -> LocatedPathRule? {
        guard let object = value as? [String: Any] else {
            diagnostics.append(diagnostic(
                location: location,
                reason: .invalidPath,
                scope: .path,
                detail: "path 必须是 object"
            ))
            return nil
        }

        let unknownFields = Set(object.keys).subtracting(pathFields).sorted()
        if !unknownFields.isEmpty {
            diagnostics.append(contentsOf: unknownFields.map {
                diagnostic(
                    location: location + "." + $0,
                    reason: .unknownField,
                    scope: .path,
                    detail: "未知 path 字段"
                )
            })
            return nil
        }

        guard let rawRoot = object["root"] as? String,
              let root = ApplicationAssociationRoot(rawValue: rawRoot)
        else {
            diagnostics.append(diagnostic(
                location: location + ".root",
                reason: .invalidPath,
                scope: .path,
                detail: "未知或缺失的 root"
            ))
            return nil
        }
        guard let template = object["template"] as? String,
              isValidTemplate(template)
        else {
            diagnostics.append(diagnostic(
                location: location + ".template",
                reason: .invalidPath,
                scope: .path,
                detail: "template 必须是受约束的精确相对路径"
            ))
            return nil
        }
        guard let rawOwnership = object["ownership"] as? String,
              let ownership = ResidualOwnership(rawValue: rawOwnership)
        else {
            diagnostics.append(diagnostic(
                location: location + ".ownership",
                reason: .invalidPath,
                scope: .path,
                detail: "未知或缺失的 ownership"
            ))
            return nil
        }

        return LocatedPathRule(
            rule: ApplicationAssociationPathRule(
                root: root,
                template: template,
                ownership: ownership
            ),
            location: location
        )
    }

    private static func removeDuplicateAndConflictingPaths(
        _ paths: [LocatedPathRule],
        diagnostics: inout [ApplicationAssociationRuleDiagnostic]
    ) -> [LocatedPathRule] {
        var order: [PathSignature] = []
        var grouped: [PathSignature: [LocatedPathRule]] = [:]
        for path in paths {
            let signature = PathSignature(root: path.rule.root, template: path.rule.template)
            if grouped[signature] == nil { order.append(signature) }
            grouped[signature, default: []].append(path)
        }

        var accepted: [LocatedPathRule] = []
        for signature in order {
            guard let group = grouped[signature], let first = group.first else { continue }
            let ownerships = Set(group.map(\.rule.ownership))
            guard ownerships.count == 1 else {
                let conflict = group.dropFirst().first(where: {
                    $0.rule.ownership != first.rule.ownership
                }) ?? first
                diagnostics.append(diagnostic(
                    location: conflict.location,
                    reason: .conflictingRule,
                    scope: .path,
                    detail: "同一 root/template 声明了冲突 ownership"
                ))
                continue
            }
            accepted.append(first)
        }
        return accepted
    }

    private static func isValidTemplate(_ template: String) -> Bool {
        guard !template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !template.contains("\0"),
              !(template as NSString).isAbsolutePath
        else { return false }

        let components = template.split(separator: "/", omittingEmptySubsequences: false)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            return false
        }

        var withoutAllowedVariables = template
        for variable in templateVariables {
            withoutAllowedVariables = withoutAllowedVariables.replacingOccurrences(
                of: "${\(variable)}",
                with: "variable"
            )
        }
        return !withoutAllowedVariables.contains("$")
            && withoutAllowedVariables.rangeOfCharacter(from: wildcardCharacters) == nil
    }

    private static func isSafeVariableValue(_ value: String) -> Bool {
        !value.isEmpty
            && !value.contains("/")
            && !value.contains("\0")
            && value.rangeOfCharacter(from: wildcardCharacters) == nil
            && value != "."
            && value != ".."
    }

    private static func isDescendant(_ path: String, of root: String) -> Bool {
        let rootComponents = URL(fileURLWithPath: root).standardized.pathComponents
        let pathComponents = URL(fileURLWithPath: path).standardized.pathComponents
        guard pathComponents.count > rootComponents.count else { return false }
        return Array(pathComponents.prefix(rootComponents.count)) == rootComponents
    }

    private static func presentedPath(
        _ canonicalPath: URL,
        canonicalRoot: URL,
        configuredRoot: URL
    ) -> URL {
        let rootComponentCount = canonicalRoot.standardized.pathComponents.count
        let suffix = canonicalPath.standardized.pathComponents.dropFirst(rootComponentCount)
        // 不在安全解析完成后再次跟随文件系统链接，避免展示路径引入第二次
        // 可竞态的解析；内部冲突判定始终使用上面的 canonicalPath。
        var presented = configuredRoot.standardizedFileURL
        for component in suffix {
            presented.appendPathComponent(component, isDirectory: false)
        }
        return presented.standardizedFileURL
    }

    /// 逐组件使用 `lstat` 区分普通缺失后缀与符号链接。普通缺失后缀是允许的
    /// 精确未来路径；符号链接（包括相对/绝对链接和链接链）的最终目标必须已
    /// 存在且可完整解析，dangling、cycle 或元数据错误一律保守拒绝。
    private static func safelyResolvingPath(_ url: URL) -> URL? {
        guard let resolved = safelyResolvingPath(
            url.standardized,
            allowMissingSuffix: true,
            visitedSymlinks: [],
            symlinkDepth: 0
        ) else { return nil }
        return resolved.standardized
    }

    private static func safelyResolvingPath(
        _ url: URL,
        allowMissingSuffix: Bool,
        visitedSymlinks: Set<String>,
        symlinkDepth: Int
    ) -> URL? {
        // `standardizedFileURL` 会在 macOS 上把 `/private/var` 重新折叠成
        // `/var`，导致手工 lstat 解析把同一个系统链接误判为 cycle。这里的
        // 递归过程只做词法标准化，展示路径由 `presentedPath` 单独生成。
        let standardized = url.standardized
        let components = standardized.pathComponents
        guard components.first == "/" else { return nil }

        var resolved = URL(fileURLWithPath: "/", isDirectory: true)
        var hasMissingSuffix = false
        for component in components.dropFirst() {
            let next = resolved.appendingPathComponent(component, isDirectory: false)
            if hasMissingSuffix {
                resolved = next
                continue
            }

            var metadata = stat()
            if lstat(next.path, &metadata) == 0 {
                guard (metadata.st_mode & S_IFMT) == S_IFLNK else {
                    resolved = next
                    continue
                }

                guard symlinkDepth < 40,
                      !visitedSymlinks.contains(next.path),
                      let destination = try? FileManager.default.destinationOfSymbolicLink(
                        atPath: next.path
                      )
                else { return nil }

                let destinationURL: URL
                if (destination as NSString).isAbsolutePath {
                    destinationURL = URL(fileURLWithPath: destination, isDirectory: false)
                } else {
                    destinationURL = resolved.appendingPathComponent(destination, isDirectory: false)
                }
                var nextVisited = visitedSymlinks
                nextVisited.insert(next.path)
                guard let resolvedDestination = safelyResolvingPath(
                    destinationURL,
                    allowMissingSuffix: false,
                    visitedSymlinks: nextVisited,
                    symlinkDepth: symlinkDepth + 1
                ) else { return nil }
                resolved = resolvedDestination
            } else if errno == ENOENT && allowMissingSuffix {
                hasMissingSuffix = true
                resolved = next
            } else {
                return nil
            }
        }
        return resolved.standardized
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        let doubleValue = number.doubleValue
        guard doubleValue.isFinite, doubleValue.rounded() == doubleValue else { return nil }
        return Int(exactly: doubleValue)
    }

    private static func stableUnique(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }

    private static func diagnostic(
        location: String,
        reason: ApplicationAssociationRuleDiagnosticReason,
        scope: ApplicationAssociationRuleDiagnosticScope,
        detail: String
    ) -> ApplicationAssociationRuleDiagnostic {
        ApplicationAssociationRuleDiagnostic(
            location: location,
            reason: reason,
            severity: scope == .document ? .fatal : .recoverable,
            scope: scope,
            detail: detail
        )
    }
}
