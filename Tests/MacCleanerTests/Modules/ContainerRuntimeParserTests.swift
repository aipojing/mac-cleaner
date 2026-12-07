import Foundation
import Testing
@testable import MacCleanerCore

/// `docker context ls` / `docker system df` 输出解析。样例取自参考机器
/// （Docker CLI 29.4、Colima 两个 profile）的真实输出格式。
@Suite("容器运行时输出解析")
struct ContainerRuntimeParserTests {
    static let contextLines = """
    {"Current":true,"Description":"colima","DockerEndpoint":"unix:///Users/u/.colima/default/docker.sock","Error":"","Name":"colima"}
    {"Current":false,"Description":"colima [profile=server-deploy]","DockerEndpoint":"unix:///Users/u/.colima/server-deploy/docker.sock","Error":"","Name":"colima-server-deploy"}
    {"Current":false,"Description":"","DockerEndpoint":"unix:///var/run/docker.sock","Error":"","Name":"default"}
    """

    @Test("context ls：逐行 JSON 与 JSON 数组两种格式都能解析")
    func parsesContextsInBothFormats() throws {
        let lines = try DockerOutputParser.contexts(from: Self.contextLines)
        #expect(lines.map(\.name) == ["colima", "colima-server-deploy", "default"])
        #expect(lines[0].endpoint == "unix:///Users/u/.colima/default/docker.sock")

        let array = "[" + Self.contextLines.split(separator: "\n").joined(separator: ",") + "]"
        let fromArray = try DockerOutputParser.contexts(from: array)
        #expect(fromArray == lines)
    }

    @Test("context ls：非法名称（可被当成参数的）被拒绝，不进入结果")
    func rejectsUnsafeContextNames() throws {
        let output = """
        {"Name":"--host=evil","DockerEndpoint":"unix:///tmp/x.sock"}
        {"Name":"ok-name_1.2","DockerEndpoint":"unix:///tmp/y.sock"}
        {"Name":"a/b","DockerEndpoint":"unix:///tmp/z.sock"}
        """
        let contexts = try DockerOutputParser.contexts(from: output)
        #expect(contexts.map(\.name) == ["ok-name_1.2"])
    }

    @Test("context ls：无法解析时抛错")
    func malformedContextsThrow() {
        #expect(throws: DockerOutputParser.ParseError.self) {
            _ = try DockerOutputParser.contexts(from: "not json")
        }
    }

    @Test("运行时类型按端点识别：Colima profile、OrbStack、Docker Desktop")
    func classifiesRuntimeByEndpoint() {
        let colima = DockerContextInfo(name: "colima", endpoint: "unix:///Users/u/.colima/default/docker.sock")
        #expect(colima.runtime == .colima)
        #expect(colima.colimaProfile == "default")
        #expect(colima.colimaInstanceName == "colima")

        let profile = DockerContextInfo(
            name: "colima-server-deploy",
            endpoint: "unix:///Users/u/.colima/server-deploy/docker.sock"
        )
        #expect(profile.colimaProfile == "server-deploy")
        #expect(profile.colimaInstanceName == "colima-server-deploy")

        let orb = DockerContextInfo(name: "orbstack", endpoint: "unix:///Users/u/.orbstack/run/docker.sock")
        #expect(orb.runtime == .orbStack)
        #expect(orb.colimaProfile == nil)

        let desktop = DockerContextInfo(name: "desktop-linux", endpoint: "unix:///Users/u/.docker/run/docker.sock")
        #expect(desktop.runtime == .dockerDesktop)

        let other = DockerContextInfo(name: "default", endpoint: "unix:///var/run/docker.sock")
        #expect(other.runtime == .other)
    }

    @Test("docker 的十进制大小字符串转换为字节")
    func parsesDockerSizes() {
        #expect(DockerOutputParser.bytes(from: "17.66GB (64%)") == 17_660_000_000)
        #expect(DockerOutputParser.bytes(from: "156.4MB (96%)") == 156_400_000)
        #expect(DockerOutputParser.bytes(from: "16.38kB") == 16_380)
        #expect(DockerOutputParser.bytes(from: "0B (0%)") == 0)
        #expect(DockerOutputParser.bytes(from: "0B") == 0)
        #expect(DockerOutputParser.bytes(from: "1.2TB") == 1_200_000_000_000)
        #expect(DockerOutputParser.bytes(from: "-3.616e+07B") == nil)
        #expect(DockerOutputParser.bytes(from: "garbage") == nil)
    }

    @Test("system df 汇总：四类可回收量与数据卷占用")
    func parsesSystemDF() throws {
        let output = """
        {"Active":"24","Reclaimable":"17.66GB (64%)","Size":"27.59GB","TotalCount":"67","Type":"Images"}
        {"Active":"11","Reclaimable":"156.4MB (96%)","Size":"161.7MB","TotalCount":"43","Type":"Containers"}
        {"Active":"27","Reclaimable":"8.529GB (75%)","Size":"11.27GB","TotalCount":"194","Type":"Local Volumes"}
        {"Active":"0","Reclaimable":"96.25MB","Size":"176.1MB","TotalCount":"10","Type":"Build Cache"}
        """
        let usage = try DockerOutputParser.diskUsage(from: output)
        #expect(usage.imagesReclaimable == 17_660_000_000)
        #expect(usage.containersReclaimable == 156_400_000)
        #expect(usage.buildCacheReclaimable == 96_250_000)
        #expect(usage.volumesSize == 11_270_000_000)
    }

    @Test("system df 缺少类别时抛错，不按 0 处理")
    func incompleteSystemDFThrows() {
        let output = """
        {"Reclaimable":"1GB","Size":"2GB","Type":"Images"}
        """
        #expect(throws: DockerOutputParser.ParseError.self) {
            _ = try DockerOutputParser.diskUsage(from: output)
        }
    }

    @Test("system df -v：悬空镜像只统计未被容器使用的无标签镜像的独占大小")
    func parsesDanglingImageBytes() throws {
        let output = """
        {"Images":[
          {"Containers":"1","Repository":"<none>","Tag":"<none>","Size":"58.7MB","SharedSize":"8.839MB","UniqueSize":"49.91MB"},
          {"Containers":"0","Repository":"<none>","Tag":"<none>","Size":"116MB","SharedSize":"85.3MB","UniqueSize":"30.61MB"},
          {"Containers":"0","Repository":"<none>","Tag":"<none>","Size":"10MB","SharedSize":"4MB","UniqueSize":"-3.616e+07B"},
          {"Containers":"0","Repository":"app","Tag":"latest","Size":"49.1MB","SharedSize":"0B","UniqueSize":"49.1MB"}
        ],"Containers":[],"Volumes":[],"BuildCache":[]}
        """
        // 第三项 UniqueSize 异常（负数），退回 Size - SharedSize = 6 MB
        #expect(try DockerOutputParser.danglingImageBytes(from: output) == 30_610_000 + 6_000_000)
    }

    @Test("prune 输出里的 Total reclaimed space 被解析")
    func parsesReclaimedSpace() {
        let output = "Deleted build cache objects:\nabc\n\nTotal reclaimed space: 96.25MB\n"
        #expect(DockerOutputParser.reclaimedBytes(from: output) == 96_250_000)
        #expect(DockerOutputParser.reclaimedBytes(from: "Total: 0B") == nil)
    }
}
