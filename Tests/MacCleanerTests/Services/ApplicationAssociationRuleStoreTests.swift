import Foundation
import Testing
@testable import MacCleanerCore

@Suite("ApplicationAssociationRuleStore Tests")
struct ApplicationAssociationRuleStoreTests {
    @Test("合法规则只展开到注入根目录下的精确路径")
    func expandsValidRuleInsideConfiguredRoot() throws {
        let roots = makeRootMapping()
        let store = ApplicationAssociationRuleStore(
            data: Data(validDocument.utf8),
            rootURLs: roots
        )

        let result = store.resolve(for: makeApp())

        #expect(store.diagnostics.isEmpty)
        #expect(result.diagnostics.isEmpty)
        #expect(result.paths.map(\.path) == [
            roots[.applicationSupport]!
                .appendingPathComponent("Acme/Widget", isDirectory: false)
                .standardizedFileURL.path
        ])
        #expect(result.paths.single?.ownership == .exclusive)
        #expect(result.paths.single?.applicationKey == makeApp().catalogKey)
    }

    @Test("未知顶层字段使文档整体失效并定位诊断")
    func rejectsUnknownTopLevelField() {
        let document = """
        {
          "version": 1,
          "applications": [],
          "unexpected": true
        }
        """
        let store = makeStore(document)

        #expect(store.applications.isEmpty)
        #expect(store.diagnostics.contains {
            $0.reason == .unknownField && $0.location == "$.unexpected"
        })
    }

    @Test("坏 application 不会丢弃其他合法 application")
    func rejectsOnlyApplicationContainingUnknownField() {
        let document = """
        {
          "version": 1,
          "applications": [
            {
              "bundleIdentifier": "com.invalid.app",
              "aliases": [],
              "paths": [],
              "unexpected": true
            },
            {
              "bundleIdentifier": "com.acme.widget",
              "aliases": [],
              "paths": [
                {"root":"caches","template":"valid","ownership":"exclusive"}
              ]
            }
          ]
        }
        """
        let store = makeStore(document)

        #expect(store.applications.map(\.bundleIdentifier) == ["com.acme.widget"])
        #expect(store.resolve(for: makeApp()).paths.count == 1)
        #expect(store.diagnostics.contains {
            $0.reason == .unknownField && $0.location == "$.applications[0].unexpected"
        })
    }

    @Test("坏 path 不会丢弃同应用的其他合法 path")
    func rejectsOnlyPathContainingUnknownField() {
        let document = """
        {
          "version": 1,
          "applications": [
            {
              "bundleIdentifier": "com.acme.widget",
              "aliases": [],
              "paths": [
                {"root":"caches","template":"bad","ownership":"exclusive","extra":1},
                {"root":"logs","template":"valid","ownership":"exclusive"}
              ]
            }
          ]
        }
        """
        let store = makeStore(document)

        #expect(store.resolve(for: makeApp()).paths.map(\.root) == [.logs])
        #expect(store.diagnostics.contains {
            $0.reason == .unknownField && $0.location == "$.applications[0].paths[0].extra"
        })
    }

    @Test("拒绝所有非精确或可能越界的模板但保留合法规则")
    func rejectsUnsafeAndNonExactTemplates() {
        let invalidTemplates = [
            "", "   ", "/tmp/absolute", "../escape", "safe/../escape",
            "safe/./child", "safe//child", "**/recursive", "prefix*", "file?.plist",
            "[ab]", "${home}/secret",
        ]
        let paths = invalidTemplates.enumerated().map { index, template in
            """
            {"root":"caches","template":\(jsonString(template)),"ownership":"exclusive"}
            """
        } + [
            """
            {"root":"caches","template":"valid/path","ownership":"exclusive"}
            """
        ]
        let store = makeStore(document(paths: paths))

        #expect(store.resolve(for: makeApp()).paths.map(\.path).single?.hasSuffix("/valid/path") == true)
        #expect(store.diagnostics.filter { $0.reason == .invalidPath }.count == invalidTemplates.count)
        for index in invalidTemplates.indices {
            #expect(store.diagnostics.contains {
                $0.location == "$.applications[0].paths[\(index)].template"
            })
        }
    }

    @Test("未知 root 与 ownership 分别拒绝且不影响合法 path")
    func rejectsUnknownRootAndOwnership() {
        let store = makeStore(document(paths: [
            #"{"root":"home","template":"one","ownership":"exclusive"}"#,
            #"{"root":"caches","template":"two","ownership":"owned"}"#,
            #"{"root":"caches","template":"three","ownership":"exclusive"}"#,
        ]))

        #expect(store.resolve(for: makeApp()).paths.map(\.path).single?.hasSuffix("/three") == true)
        #expect(store.diagnostics.contains {
            $0.location == "$.applications[0].paths[0].root"
        })
        #expect(store.diagnostics.contains {
            $0.location == "$.applications[0].paths[1].ownership"
        })
    }

    @Test("同一路径声明冲突 ownership 时整组拒绝")
    func rejectsConflictingDuplicateRules() {
        let store = makeStore(document(paths: [
            #"{"root":"caches","template":"same","ownership":"exclusive"}"#,
            #"{"root":"caches","template":"same","ownership":"shared"}"#,
            #"{"root":"caches","template":"other","ownership":"exclusive"}"#,
        ]))

        #expect(store.resolve(for: makeApp()).paths.map(\.path).single?.hasSuffix("/other") == true)
        #expect(store.diagnostics.contains {
            $0.reason == .conflictingRule && $0.location == "$.applications[0].paths[1]"
        })
    }

    @Test("完全相同的重复规则只产生一个精确路径")
    func deduplicatesIdenticalRules() {
        let store = makeStore(document(paths: [
            #"{"root":"caches","template":"same","ownership":"exclusive"}"#,
            #"{"root":"caches","template":"same","ownership":"exclusive"}"#,
        ]))

        #expect(store.resolve(for: makeApp()).paths.count == 1)
        #expect(store.diagnostics.isEmpty)
    }

    @Test("变量中的路径分隔符和双点不会逃逸或扩大规则")
    func rejectsUnsafeVariableValues() {
        let store = makeStore(document(paths: [
            #"{"root":"caches","template":"${appName}/data","ownership":"exclusive"}"#,
            #"{"root":"logs","template":"${vendor}/${product}","ownership":"exclusive"}"#,
        ]))
        let app = makeApp(name: "../../Outside", vendor: "Acme/Other", product: "Wid..get")

        let result = store.resolve(for: app)

        #expect(result.paths.isEmpty)
        #expect(result.diagnostics.count == 2)
        #expect(result.diagnostics.allSatisfy { $0.reason == .unsafeExpansion })
    }

    @Test("根内符号链接指向根外时拒绝展开")
    func rejectsSymlinkEscape() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("association-symlink-\(UUID().uuidString)", isDirectory: true)
        let allowed = base.appendingPathComponent("allowed", isDirectory: true)
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: allowed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: allowed.appendingPathComponent("link"),
            withDestinationURL: outside
        )
        defer { try? FileManager.default.removeItem(at: base) }

        var roots = makeRootMapping()
        roots[.caches] = allowed
        let store = ApplicationAssociationRuleStore(
            data: Data(document(paths: [
                #"{"root":"caches","template":"link/private","ownership":"exclusive"}"#
            ]).utf8),
            rootURLs: roots
        )

        let result = store.resolve(for: makeApp())

        #expect(result.paths.isEmpty)
        #expect(result.diagnostics.single?.reason == .unsafeExpansion)
    }

    @Test("同 bundle ID 的不同安装实例按 catalog key 独立展开")
    func keepsDuplicateBundleInstallationsIndependent() {
        let store = makeStore(document(paths: [
            #"{"root":"caches","template":"${appName}","ownership":"exclusive"}"#
        ]))
        let first = makeApp(path: "/Applications/Widget.app", name: "Widget Stable")
        let second = makeApp(path: "/Applications/Beta/Widget.app", name: "Widget Beta")

        let firstResult = store.resolve(for: first)
        let secondResult = store.resolve(for: second)

        #expect(firstResult.paths.single?.applicationKey == first.catalogKey)
        #expect(secondResult.paths.single?.applicationKey == second.catalogKey)
        #expect(firstResult.paths.single?.path != secondResult.paths.single?.path)
    }

    @Test("aliases 不会让其他 bundle ID 获得可删除路径")
    func aliasesAreNotAssociationEvidence() {
        let store = makeStore(validDocument)
        let unrelated = InstalledApp(
            name: "Widget",
            bundleID: "com.other.widget",
            version: "1",
            path: "/Applications/Other.app",
            bundleSize: 1
        )

        #expect(store.resolve(for: unrelated).paths.isEmpty)
    }

    @Test("不支持的版本或无法解析的顶层文档整体拒绝")
    func rejectsUnsupportedOrMalformedDocuments() {
        let unsupported = makeStore(#"{"version":2,"applications":[]}"#)
        let malformed = makeStore(#"["not", "an", "object"]"#)

        #expect(unsupported.applications.isEmpty)
        #expect(unsupported.diagnostics.single?.reason == .unsupportedVersion)
        #expect(malformed.applications.isEmpty)
        #expect(malformed.diagnostics.single?.reason == .invalidDocument)
    }

    @Test("Bundle.module 默认资源可加载且只包含已验证应用")
    func loadsBundledRules() {
        let store = ApplicationAssociationRuleStore(rootURLs: makeRootMapping())
        let bundleIdentifiers = Set(store.applications.map(\.bundleIdentifier))

        #expect(store.diagnostics.isEmpty)
        #expect(bundleIdentifiers == [
            "5ZSL2CJU2T.com.dingtalk.mac",
            "com.electron.lark",
            "com.google.Chrome",
            "com.microsoft.VSCode",
            "com.tencent.xinWeChat",
            "org.mozilla.firefox",
        ])

        let chrome = InstalledApp(
            name: "Google Chrome",
            bundleID: "com.google.Chrome",
            version: "1",
            path: "/Applications/Google Chrome.app",
            bundleSize: 1
        )
        let resolution = store.resolve(for: chrome)
        #expect(!resolution.paths.isEmpty)
        #expect(resolution.diagnostics.isEmpty)
    }

    @Test("规则 store 不创建不存在的根目录或持久索引")
    func doesNotCreateRootsOrPersistentIndex() {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("association-no-index-\(UUID().uuidString)", isDirectory: true)
        var roots = makeRootMapping()
        roots[.caches] = base.appendingPathComponent("missing/root", isDirectory: true)
        let store = ApplicationAssociationRuleStore(
            data: Data(document(paths: [
                #"{"root":"caches","template":"exact","ownership":"exclusive"}"#
            ]).utf8),
            rootURLs: roots
        )

        _ = store.resolve(for: makeApp())

        #expect(!FileManager.default.fileExists(atPath: base.path))
    }

    @Test("生产根映射只覆盖标准用户与系统服务目录")
    func defaultRootsStayInsideStandardServiceDirectories() {
        let roots = ApplicationAssociationRuleStore.defaultRootURLs(
            homeDirectory: "/Users/fixture"
        )

        #expect(roots.count == ApplicationAssociationRoot.allCases.count)
        #expect(roots[.applicationSupport]?.path == "/Users/fixture/Library/Application Support")
        #expect(roots[.caches]?.path == "/Users/fixture/Library/Caches")
        #expect(roots[.launchAgents]?.path == "/Users/fixture/Library/LaunchAgents")
        #expect(roots[.launchDaemons]?.path == "/Library/LaunchDaemons")
        #expect(roots[.userDiagnosticReports]?.path == "/Users/fixture/Library/Logs/DiagnosticReports")
        #expect(roots[.systemDiagnosticReports]?.path == "/Library/Logs/DiagnosticReports")
        #expect(roots.values.allSatisfy { $0.path != "/" })
    }

    private var validDocument: String {
        """
        {
          "version": 1,
          "applications": [
            {
              "bundleIdentifier": "com.acme.widget",
              "aliases": ["Widget"],
              "paths": [
                {
                  "root": "applicationSupport",
                  "template": "${vendor}/${product}",
                  "ownership": "exclusive"
                }
              ]
            }
          ]
        }
        """
    }

    private func document(paths: [String]) -> String {
        """
        {
          "version": 1,
          "applications": [
            {
              "bundleIdentifier": "com.acme.widget",
              "aliases": ["Widget"],
              "paths": [\(paths.joined(separator: ","))]
            }
          ]
        }
        """
    }

    private func makeStore(_ document: String) -> ApplicationAssociationRuleStore {
        ApplicationAssociationRuleStore(
            data: Data(document.utf8),
            rootURLs: makeRootMapping()
        )
    }

    private func jsonString(_ value: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: [value])
        let array = String(decoding: data, as: UTF8.self)
        return String(array.dropFirst().dropLast())
    }

    private func makeRootMapping() -> [ApplicationAssociationRoot: URL] {
        let base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("mac-cleaner-association-tests", isDirectory: true)
        return Dictionary(uniqueKeysWithValues: ApplicationAssociationRoot.allCases.map {
            ($0, base.appendingPathComponent($0.rawValue, isDirectory: true))
        })
    }

    private func makeApp(
        path: String = "/Applications/Widget.app",
        name: String = "Widget",
        vendor: String? = "Acme",
        product: String? = "Widget"
    ) -> InstalledApp {
        InstalledApp(
            catalogKey: ApplicationCatalogKey(
                bundleIdentifier: "com.acme.widget",
                canonicalPath: path
            ),
            name: name,
            executableName: "Widget",
            bundleID: "com.acme.widget",
            version: "1.0",
            path: path,
            bundleSize: 1,
            iconPath: nil,
            vendorToken: vendor,
            productToken: product,
            fileIdentity: nil
        )
    }
}

private extension Collection {
    var single: Element? {
        count == 1 ? first : nil
    }
}
