import Foundation
import Testing
@testable import MacCleanerCore

/// M2 大文件模块的安全边界（A2.1、A2.2、A2.3、A2.5）。
///
/// 夹具建在临时主目录；用小阈值（4 KB）配少量真实数据代替真正的大文件。
@Suite("Large file safety boundary")
struct LargeFileSafetyTests {
    private static let threshold: Int64 = 4 * 1024
    private static let payload = String(repeating: "x", count: 16 * 1024)

    private func module(_ home: TemporaryHome) -> LargeFileScannerModule {
        LargeFileScannerModule(
            scanRoot: home.path,
            minAllocatedSize: Self.threshold,
            limit: 100,
            homeDirectory: home.path
        )
    }

    private func scan(_ home: TemporaryHome) async throws -> [CleanableItem] {
        try await module(home).scan(context: ScanContext()).items
    }

    private func item(_ items: [CleanableItem], _ home: TemporaryHome, _ relative: String) throws -> CleanableItem {
        try #require(items.first { $0.path == home.path(relative) }, "缺少条目 \(relative)")
    }

    // MARK: - A2.1

    @Test("A2.1 ~/.colima 下的 datadisk 带 vm-disk 不带 user-file")
    func colimaDataDiskTaggedVMDisk() async throws {
        let home = try TemporaryHome.fixture(files: [
            ".colima/_lima/_disks/x/datadisk": Self.payload,
        ])
        defer { home.remove() }

        let disk = try item(try await scan(home), home, ".colima/_lima/_disks/x/datadisk")
        #expect(disk.evidenceTags.contains("vm-disk"))
        #expect(!disk.evidenceTags.contains("user-file"))
    }

    @Test(
        "A2.1 vm-disk 其余判定：容器目录、磁盘镜像扩展名、磁盘文件名",
        arguments: [
            ".lima/default/diffdisk.bin",
            ".orbstack/data/blob.img",
            "vms/ubuntu.qcow2",
            "vms/win.vmdk",
            "vms/old.VDI",
            "elsewhere/basedisk",
            "elsewhere/diffdisk",
            "docker-backup/Docker.raw",
            ".colima/default/state.sqlite",
        ]
    )
    func otherVMDiskRules(relative: String) async throws {
        let home = try TemporaryHome.fixture(files: [relative: Self.payload])
        defer { home.remove() }

        let found = try item(try await scan(home), home, relative)
        #expect(found.evidenceTags.contains("vm-disk"), "\(relative) 应为 vm-disk")
        #expect(!found.evidenceTags.contains("user-file"))
    }

    // MARK: - A2.2

    @Test("A2.2 清理 ~/.colima 条目：失败原因 unsafeTarget，文件仍在，信息指向专门模块")
    func colimaCleanupRejected() async throws {
        let home = try TemporaryHome.fixture(files: [
            ".colima/_lima/_disks/x/datadisk": Self.payload,
        ])
        defer { home.remove() }
        let disk = try item(try await scan(home), home, ".colima/_lima/_disks/x/datadisk")

        for dryRun in [true, false] {
            let report = try await module(home).clean(items: [disk], dryRun: dryRun)
            #expect(report.successCount == 0)
            let failure = try #require(report.failedItems.first)
            #expect(failure.reason == .unsafeTarget)
            #expect(failure.error.contains(ModuleIdentifier.docker.displayName), "失败信息应指向 Docker 模块: \(failure.error)")
        }
        #expect(FileManager.default.fileExists(atPath: disk.path))
    }

    @Test(
        "A2.2 其余受保护子树同样拒绝删除并指向对应模块",
        arguments: [
            (".lima/default/diffdisk", ModuleIdentifier.docker),
            (".orbstack/data/data.img.raw", ModuleIdentifier.docker),
            (".cache/huggingface/hub/models--a--b/blobs/abc", ModuleIdentifier.aiToolCaches),
        ]
    )
    func otherProtectedSubtreesRejected(relative: String, owner: ModuleIdentifier) async throws {
        let home = try TemporaryHome.fixture(files: [relative: Self.payload])
        defer { home.remove() }
        let found = try item(try await scan(home), home, relative)

        let report = try await module(home).clean(items: [found], dryRun: false)
        let failure = try #require(report.failedItems.first)
        #expect(failure.reason == .unsafeTarget)
        #expect(failure.error.contains(owner.displayName))
        #expect(FileManager.default.fileExists(atPath: found.path))
    }

    @Test("A2.2 受保护子树之外的普通大文件仍可删除")
    func ordinaryLargeFileStillDeletable() async throws {
        let home = try TemporaryHome.fixture(files: ["Downloads/big.bin": Self.payload])
        defer { home.remove() }
        let found = try item(try await scan(home), home, "Downloads/big.bin")

        let report = try await module(home).clean(items: [found], dryRun: true)
        #expect(report.successCount == 1)
        #expect(report.failedItems.isEmpty)
    }

    // MARK: - A2.3

    @Test(
        "A2.3 database / model-weights / tool-state / user-file 分类",
        arguments: [
            ("data/big.sqlite", "database"),
            ("data/big.SQLITE3", "database"),
            ("data/app.db", "database"),
            ("models/model.safetensors", "model-weights"),
            ("models/llama.gguf", "model-weights"),
            ("models/sd.ckpt", "model-weights"),
            ("models/net.pt", "model-weights"),
            ("models/net.onnx", "model-weights"),
            ("cache/huggingface/hub/models--a--b/blobs/abc", "model-weights"),
            (".sometool/blob.bin", "tool-state"),
            (".sometool/nested/deep/blob.bin", "tool-state"),
            (".sometool/model.gguf", "model-weights"),
            (".sometool/state.db", "database"),
            ("Downloads/big.bin", "user-file"),
        ]
    )
    func restrictedKinds(relative: String, expected: String) async throws {
        let home = try TemporaryHome.fixture(files: [relative: Self.payload])
        defer { home.remove() }

        let found = try item(try await scan(home), home, relative)
        #expect(found.evidenceTags.contains(expected), "\(relative) 应带 \(expected)，实际 \(found.evidenceTags)")
        if expected != "user-file" {
            #expect(!found.evidenceTags.contains("user-file"))
        }
    }

    @Test("A2.3 同目录存在同名 -wal 文件时判为 database")
    func walSiblingMeansDatabase() async throws {
        let home = try TemporaryHome.fixture(files: [
            "data/store.data": Self.payload,
            "data/store.data-wal": "wal",
        ])
        defer { home.remove() }

        let found = try item(try await scan(home), home, "data/store.data")
        #expect(found.evidenceTags.contains("database"))
    }

    @Test("A2.3 主目录第一层的隐藏文件本身不是 tool-state（只认隐藏目录之下）")
    func topLevelHiddenFileIsNotToolState() async throws {
        let home = try TemporaryHome.fixture(files: [".bigfile": Self.payload])
        defer { home.remove() }

        let found = try item(try await scan(home), home, ".bigfile")
        #expect(!found.evidenceTags.contains("tool-state"))
    }

    // MARK: - A2.5

    @Test("A2.5 已识别构建产物目录内的超阈值文件不出现在大文件结果里")
    func artifactDirectoriesSkipped() async throws {
        let home = try TemporaryHome.fixture(files: [
            "code/rust/Cargo.toml": "[package]",
            "code/rust/target/debug/app": Self.payload,
            "code/py/.venv/pyvenv.cfg": "home = /usr",
            "code/py/.venv/lib/big.so": Self.payload,
            "code/app/build.gradle": "",
            "code/app/build/outputs/app.apk": Self.payload,
            "code/swift/Package.swift": "",
            "code/swift/.build/debug/tool": Self.payload,
            "stuff/target/keep.bin": Self.payload,
        ])
        defer { home.remove() }

        let paths = Set(try await scan(home).map(\.path))
        #expect(!paths.contains(home.path("code/rust/target/debug/app")))
        #expect(!paths.contains(home.path("code/py/.venv/lib/big.so")))
        #expect(!paths.contains(home.path("code/app/build/outputs/app.apk")))
        #expect(!paths.contains(home.path("code/swift/.build/debug/tool")))
        // 没有证据的同名目录不是构建产物，照常列出
        #expect(paths.contains(home.path("stuff/target/keep.bin")))
    }

    @Test("A2.5 DiskScanner.largeFiles(under:) 同样跳过已识别的构建产物目录")
    func diskScannerSkipsArtifacts() throws {
        let home = try TemporaryHome.fixture(files: [
            "code/rust/Cargo.toml": "[package]",
            "code/rust/target/debug/app": Self.payload,
            "stuff/target/keep.bin": Self.payload,
        ])
        defer { home.remove() }

        let paths = Set(DiskScanner().largeFiles(under: home.path, minSize: Self.threshold).map(\.path))
        #expect(!paths.contains(home.path("code/rust/target/debug/app")))
        #expect(paths.contains(home.path("stuff/target/keep.bin")))
    }
}
