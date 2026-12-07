import Foundation
import Testing
@testable import MacCleanerCore

/// A1.3：规则表每一行各有一个命中用例和一个缺少证据的不命中用例。
@Suite("Project artifact rules")
struct ProjectArtifactRulesTests {
    /// 夹具：项目目录 + 产物目录 + 证据文件。
    /// evidence 以 "sibling:" 开头表示放在项目目录（产物目录同级），
    /// 以 "inside:" 开头表示放在产物目录内。
    struct Case: Sendable, CustomTestStringConvertible {
        let directory: String
        let evidence: [String]
        let ecosystem: String?
        var testDescription: String { "\(directory) + \(evidence) -> \(ecosystem ?? "nil")" }
    }

    static let hits: [Case] = [
        Case(directory: "target", evidence: ["sibling:Cargo.toml"], ecosystem: "cargo"),
        Case(directory: "target", evidence: ["inside:CACHEDIR.TAG"], ecosystem: "cargo"),
        Case(directory: "target", evidence: ["sibling:pom.xml"], ecosystem: "maven"),
        Case(directory: "target", evidence: ["sibling:pom.xml", "sibling:Cargo.toml"], ecosystem: "cargo"),
        Case(directory: "target", evidence: ["sibling:pom.xml", "inside:CACHEDIR.TAG"], ecosystem: "cargo"),
        Case(directory: "node_modules", evidence: ["sibling:package.json"], ecosystem: "node"),
        Case(directory: ".venv", evidence: ["inside:pyvenv.cfg"], ecosystem: "python-venv"),
        Case(directory: "venv", evidence: ["inside:pyvenv.cfg"], ecosystem: "python-venv"),
        Case(directory: ".next", evidence: ["sibling:package.json"], ecosystem: "node"),
        Case(directory: ".nuxt", evidence: ["sibling:package.json"], ecosystem: "node"),
        Case(directory: ".turbo", evidence: ["sibling:package.json"], ecosystem: "node"),
        Case(directory: ".dart_tool", evidence: ["sibling:pubspec.yaml"], ecosystem: "dart"),
        Case(directory: "build", evidence: ["sibling:pubspec.yaml"], ecosystem: "flutter"),
        Case(directory: "build", evidence: ["sibling:build.gradle"], ecosystem: "gradle"),
        Case(directory: "build", evidence: ["sibling:build.gradle.kts"], ecosystem: "gradle"),
        Case(directory: ".gradle", evidence: ["sibling:settings.gradle"], ecosystem: "gradle"),
        Case(directory: ".gradle", evidence: ["sibling:settings.gradle.kts"], ecosystem: "gradle"),
        Case(directory: ".gradle", evidence: ["sibling:build.gradle"], ecosystem: "gradle"),
        Case(directory: ".gradle", evidence: ["sibling:build.gradle.kts"], ecosystem: "gradle"),
        Case(directory: "Pods", evidence: ["sibling:Podfile"], ecosystem: "cocoapods"),
        Case(directory: ".build", evidence: ["sibling:Package.swift"], ecosystem: "swiftpm"),
    ]

    static let misses: [Case] = [
        Case(directory: "target", evidence: [], ecosystem: nil),
        Case(directory: "target", evidence: ["sibling:package.json"], ecosystem: nil),
        Case(directory: "node_modules", evidence: [], ecosystem: nil),
        Case(directory: ".venv", evidence: ["sibling:pyvenv.cfg"], ecosystem: nil),
        Case(directory: "venv", evidence: [], ecosystem: nil),
        Case(directory: ".next", evidence: [], ecosystem: nil),
        Case(directory: ".nuxt", evidence: [], ecosystem: nil),
        Case(directory: ".turbo", evidence: [], ecosystem: nil),
        Case(directory: ".dart_tool", evidence: [], ecosystem: nil),
        Case(directory: "build", evidence: ["sibling:package.json"], ecosystem: nil),
        Case(directory: ".gradle", evidence: [], ecosystem: nil),
        Case(directory: "Pods", evidence: [], ecosystem: nil),
        Case(directory: ".build", evidence: [], ecosystem: nil),
        Case(directory: "dist", evidence: ["sibling:package.json"], ecosystem: nil),
        // 证据必须是文件：同名目录不算证据
        Case(directory: "node_modules", evidence: ["sibling-dir:package.json"], ecosystem: nil),
    ]

    @Test("A1.3 命中：证据满足时返回对应生态标签", arguments: hits)
    func hit(_ testCase: Case) throws {
        let artifact = try Self.makeFixture(testCase)
        defer { Self.cleanup(artifact) }
        let match = ProjectArtifactRules.match(artifactPath: artifact)
        #expect(match?.ecosystem == testCase.ecosystem)
        #expect(match?.artifactPath == artifact)
    }

    @Test("A1.3 不命中：缺少证据时返回 nil", arguments: misses)
    func miss(_ testCase: Case) throws {
        let artifact = try Self.makeFixture(testCase)
        defer { Self.cleanup(artifact) }
        #expect(ProjectArtifactRules.match(artifactPath: artifact) == nil)
    }

    @Test("证据路径与生态：Cargo.toml 优先于 pom.xml")
    func evidencePathReported() throws {
        let artifact = try Self.makeFixture(
            Case(directory: "target", evidence: ["sibling:Cargo.toml"], ecosystem: "cargo")
        )
        defer { Self.cleanup(artifact) }
        let project = (artifact as NSString).deletingLastPathComponent
        #expect(ProjectArtifactRules.match(artifactPath: artifact)?.evidencePath == project + "/Cargo.toml")
    }

    @Test("A1.15 incremental 路径形状：只认 <profile>/incremental 与 <triple>/<profile>/incremental")
    func incrementalShape() {
        let target = "/p/proj/target"
        #expect(ProjectArtifactRules.incrementalTargetPath(of: "/p/proj/target/debug/incremental") == target)
        #expect(ProjectArtifactRules.incrementalTargetPath(
            of: "/p/proj/target/aarch64-apple-darwin/release/incremental"
        ) == target)
        #expect(ProjectArtifactRules.incrementalTargetPath(of: "/p/proj/target/debug/build/x/incremental") == nil)
        #expect(ProjectArtifactRules.incrementalTargetPath(of: "/p/proj/target/incremental") == nil)
        #expect(ProjectArtifactRules.incrementalTargetPath(of: "/p/proj/out/debug/incremental") == nil)
        #expect(ProjectArtifactRules.incrementalTargetPath(of: "/p/proj/target/debug/cache") == nil)
    }

    @Test("规则目录名集合覆盖规则表")
    func directoryNames() {
        #expect(ProjectArtifactRules.directoryNames == [
            "target", "node_modules", ".venv", "venv", ".next", ".nuxt", ".turbo",
            ".dart_tool", "build", ".gradle", "Pods", ".build",
        ])
    }

    // MARK: - 夹具

    static func makeFixture(_ testCase: Case) throws -> String {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("par-\(UUID().uuidString)")
        let project = base.appendingPathComponent("proj")
        let artifact = project.appendingPathComponent(testCase.directory)
        try fm.createDirectory(at: artifact, withIntermediateDirectories: true)
        for spec in testCase.evidence {
            let parts = spec.split(separator: ":", maxSplits: 1).map(String.init)
            switch parts[0] {
            case "sibling":
                fm.createFile(atPath: project.appendingPathComponent(parts[1]).path, contents: Data("x".utf8))
            case "inside":
                fm.createFile(atPath: artifact.appendingPathComponent(parts[1]).path, contents: Data("x".utf8))
            default:
                try fm.createDirectory(at: project.appendingPathComponent(parts[1]), withIntermediateDirectories: true)
            }
        }
        return artifact.path
    }

    /// 删除夹具根（产物目录上两级）。
    static func cleanup(_ artifact: String) {
        let base = ((artifact as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
        try? FileManager.default.removeItem(atPath: base)
    }
}
