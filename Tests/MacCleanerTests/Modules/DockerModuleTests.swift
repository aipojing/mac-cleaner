import Testing
import Foundation
import Darwin
@testable import MacCleanerCore

@Suite("DockerModule Tests")
struct DockerModuleTests {

    /// 隔离的临时主目录 fixture：虚拟磁盘、buildx 构建缓存、
    /// 应用缓存（>100KB）、容器日志各一份，不触碰真实主目录。
    private func makeDockerHome() throws -> TemporaryHome {
        try TemporaryHome.fixture(files: [
            "Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw": "disk-image-content",
            ".docker/buildx/cache.db": "buildx-cache-content-for-size",
            "Library/Caches/com.docker.docker/blob.bin": String(repeating: "c", count: 200_000),
            "Library/Containers/com.docker.docker/Data/log/vm/docker.log": "docker-log-content",
        ])
    }

    @Test("Docker module has correct identifier")
    func correctIdentifier() {
        let module = DockerModule()
        #expect(module.identifier == .docker)
        #expect(module.displayName == "Docker")
    }

    @Test("Docker module availability follows fixture data directory")
    func availabilityCheck() throws {
        let withDocker = try makeDockerHome()
        defer { withDocker.remove() }
        #expect(DockerModule(homeDirectory: withDocker.url).isAvailable())

        let withoutDocker = try TemporaryHome.fixture()
        defer { withoutDocker.remove() }
        #expect(!DockerModule(homeDirectory: withoutDocker.url).isAvailable())
    }

    @Test("Scan produces items with docker category")
    func scanCategory() async throws {
        let home = try makeDockerHome()
        defer { home.remove() }

        let result = try await DockerModule(homeDirectory: home.url).scan(context: ScanContext())
        #expect(!result.items.isEmpty)
        for item in result.items {
            #expect(item.category == .docker)
        }
    }

    @Test("Docker 构建缓存尺寸来自共享遍历快照")
    func buildCacheSizeUsesTraversalSnapshot() async throws {
        let home = try TemporaryHome.fixture(files: [
            ".docker/buildx/tiny.db": "tiny",
        ])
        defer { home.remove() }

        let buildxPath = home.path(".docker/buildx")
        let snapshotSize: Int64 = 123_456_789
        let module = DockerModule(homeDirectory: home.url)
        let fallback = ModuleDirectoryFallbackRecorder()
        let store = TraversalSnapshotStore(
            roots: module.directorySizeRoots,
            builder: ModuleSnapshotBuilder(snapshots: [
                buildxPath: [buildxPath: moduleMeasurement(snapshotSize)],
            ]),
            fallback: fallback
        )

        let result = try await module.scan(context: ScanContext(traversalStore: store))

        #expect(module.directorySizeRoots.contains(buildxPath))
        #expect(!module.directorySizeRoots.contains(home.url.path))
        #expect(result.items.first { $0.path == buildxPath }?.size == snapshotSize)
        #expect(await fallback.requestedPaths.isEmpty)
    }

    @Test("Scan items have valid subcategories")
    func scanSubcategories() async throws {
        let home = try makeDockerHome()
        defer { home.remove() }

        let result = try await DockerModule(homeDirectory: home.url).scan(context: ScanContext())
        let validSubcategories: Set<String> = ["disk-image", "build-cache", "app-cache", "logs"]
        #expect(!result.items.isEmpty)
        for item in result.items {
            #expect(
                validSubcategories.contains(item.subcategory ?? ""),
                "Invalid subcategory: \(item.subcategory ?? "nil")"
            )
        }
        // fixture 覆盖全部四类来源
        #expect(Set(result.items.compactMap(\.subcategory)) == validSubcategories)
    }

    @Test("DryRun does not delete Docker files")
    func dryRunSafety() async throws {
        let home = try makeDockerHome()
        defer { home.remove() }

        let module = DockerModule(homeDirectory: home.url)
        let result = try await module.scan(context: ScanContext())
        let firstItem = try #require(result.items.first)

        let report = try await module.clean(items: [firstItem], dryRun: true)
        #expect(report.dryRun)
        #expect(FileManager.default.fileExists(atPath: firstItem.path))
    }

    @Test("ModuleIdentifier.docker has correct raw value")
    func moduleIdentifierRawValue() {
        #expect(ModuleIdentifier.docker.rawValue == "docker")
        #expect(ModuleIdentifier.docker.displayName == "Docker")
    }

    @Test("Docker registered in ModuleRegistry")
    func registeredInRegistry() {
        let module = ModuleRegistry.module(for: .docker)
        #expect(module != nil)
        #expect(module?.identifier == .docker)
    }

    @Test("Docker contexts 不作为缓存候选")
    func excludesDockerContexts() async throws {
        let home = try TemporaryHome.fixture(
            files: [
                ".docker/buildx/cache.db": "buildx-cache-content-for-size",
                ".docker/contexts/meta/ctx/meta.json": "{\"name\":\"ctx\"}",
            ]
        )
        defer { home.remove() }

        let module = DockerModule(homeDirectory: home.url)
        let result = try await module.scan(context: ScanContext())
        let paths = Set(result.items.map(\.path))

        #expect(paths.contains(home.path(".docker/buildx")))
        #expect(!paths.contains(home.path(".docker/contexts")))
    }

    @Test("Docker.raw 显示已分配大小")
    func dockerRawUsesAllocatedSize() async throws {
        let home = try TemporaryHome.fixture()
        defer { home.remove() }
        let path = home.path("Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw")
        let logicalSize = 8 * 1024 * 1024
        let allocated = try Self.writeSparseFile(at: path, logicalSize: logicalSize)
        #expect(allocated > 0)
        #expect(allocated < Int64(logicalSize))

        let result = try await DockerModule(homeDirectory: home.url).scan(context: ScanContext())
        let item = try #require(result.items.first { $0.path == path })
        #expect(item.size == allocated)
    }

    private static func writeSparseFile(at path: String, logicalSize: Int) throws -> Int64 {
        let directory = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let fd = open(path, O_RDWR | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard ftruncate(fd, off_t(logicalSize)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var byte: UInt8 = 1
        guard lseek(fd, off_t(logicalSize - 1), SEEK_SET) == off_t(logicalSize - 1),
              write(fd, &byte, 1) == 1 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var hole = PunchHole(fp_offset: 0, fp_length: off_t(logicalSize - 4096))
        guard fcntl(fd, F_PUNCHHOLE, &hole) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return max(0, Int64(info.st_blocks)) * 512
    }

    private struct PunchHole {
        var fp_flags: UInt32 = 0
        var reserved: UInt32 = 0
        var fp_offset: off_t = 0
        var fp_length: off_t = 0
    }
}
