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
        var paths: [ResolvedApplicationAssociationPath] = []
        var resolutionDiagnostics: [ApplicationAssociationRuleDiagnostic] = []

        for locatedRule in locatedRules {
            let pathRule = locatedRule.rule
            guard let rootURL = rootURLs[pathRule.root] else {
                resolutionDiagnostics.append(Self.diagnostic(
                    location: locatedRule.location,
                    reason: .missingRoot,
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
                    detail: "变量 \(unsafeVariable) 缺失或包含不安全路径内容"
                ))
                continue
            }

            let canonicalRoot = Self.resolvingExistingSymlinkPrefixes(rootURL)
            let candidate = Self.resolvingExistingSymlinkPrefixes(canonicalRoot
                .appendingPathComponent(expanded, isDirectory: false)
                .standardizedFileURL)
            guard Self.isDescendant(candidate.path, of: canonicalRoot.path) else {
                resolutionDiagnostics.append(Self.diagnostic(
                    location: locatedRule.location + ".template",
                    reason: .unsafeExpansion,
                    detail: "展开路径越过配置根目录"
                ))
                continue
            }

            paths.append(ResolvedApplicationAssociationPath(
                applicationKey: application.catalogKey,
                path: candidate.path,
                ownership: pathRule.ownership,
                root: pathRule.root
            ))
        }

        return ApplicationAssociationResolution(
            paths: paths.sorted { lhs, rhs in
                if lhs.path != rhs.path { return lhs.path < rhs.path }
                return lhs.root.rawValue < rhs.root.rawValue
            },
            diagnostics: resolutionDiagnostics
        )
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
                detail: "aliases 必须是字符串数组"
            ))
            return nil
        }
        guard let rawPaths = object["paths"] as? [Any] else {
            diagnostics.append(diagnostic(
                location: location + ".paths",
                reason: .invalidApplication,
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
            && !value.contains("..")
            && !value.contains("\0")
            && value.rangeOfCharacter(from: wildcardCharacters) == nil
            && value != "."
    }

    private static func isDescendant(_ path: String, of root: String) -> Bool {
        let rootComponents = URL(fileURLWithPath: root).standardizedFileURL.pathComponents
        let pathComponents = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
        guard pathComponents.count > rootComponents.count else { return false }
        return Array(pathComponents.prefix(rootComponents.count)) == rootComponents
    }

    /// `URL.resolvingSymlinksInPath()` 在最终目标尚不存在时可能不会解析中间
    /// 符号链接。逐组件解析已存在前缀，可在不枚举目录的前提下阻止规则穿过
    /// 根内 symlink 指向根外。
    private static func resolvingExistingSymlinkPrefixes(_ url: URL) -> URL {
        let standardized = url.standardizedFileURL
        let components = standardized.pathComponents
        guard !components.isEmpty else { return standardized }

        var resolved = URL(fileURLWithPath: components[0], isDirectory: true)
        for component in components.dropFirst() {
            let next = resolved.appendingPathComponent(component, isDirectory: false)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: next.path, isDirectory: &isDirectory) {
                resolved = next.resolvingSymlinksInPath()
            } else {
                resolved = next
            }
        }
        return resolved.standardizedFileURL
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
        detail: String
    ) -> ApplicationAssociationRuleDiagnostic {
        ApplicationAssociationRuleDiagnostic(
            location: location,
            reason: reason,
            detail: detail
        )
    }
}
