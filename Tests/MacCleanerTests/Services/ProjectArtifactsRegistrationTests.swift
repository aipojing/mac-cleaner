import Foundation
import Testing
@testable import MacCleanerCore

/// 标识与注册（设计文档“一、标识与注册”）。
@Suite("Project artifacts registration")
struct ProjectArtifactsRegistrationTests {
    @Test("标识 raw value 与中文显示名")
    func identifier() {
        #expect(ModuleIdentifier(rawValue: "project-artifacts") == .projectArtifacts)
        #expect(ModuleIdentifier.projectArtifacts.displayName == "项目构建产物")
    }

    @Test("注册位置在 largeFiles 之前，并接收替代 home")
    func registeredBeforeLargeFiles() throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let ids = ModuleRegistry.allModules(homeDirectory: home.url).map(\.identifier)
        let index = try #require(ids.firstIndex(of: .projectArtifacts))
        #expect(ids[index + 1] == .largeFiles)

        let module = try #require(
            ModuleRegistry.modules(for: [.projectArtifacts], homeDirectory: home.url).first
                as? ProjectArtifactsModule
        )
        #expect(module.effectiveRoots().roots == [ProjectRootValidator.canonical(home.path)])
    }

    @Test("扫描根覆盖经注册表传入模块")
    func registryPassesRootOverrides() throws {
        let home = try TemporaryHome.fixture(files: ["work/keep": "x"])
        defer { home.remove() }
        let work = home.path("work")
        let module = try #require(
            ModuleRegistry.modules(for: [.projectArtifacts], homeDirectory: home.url, projectRoots: [work]).first
                as? ProjectArtifactsModule
        )
        #expect(module.effectiveRoots().roots == [ProjectRootValidator.canonical(work)])
    }

    @Test("开发环境瘦身方案不包含本模块")
    func devSlimDownExcludesModule() {
        #expect(!(CleaningProfile.devSlimDown.moduleIDs ?? []).contains("project-artifacts"))
    }
}
